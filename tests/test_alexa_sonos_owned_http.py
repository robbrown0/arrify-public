"""Owned Sonos HTTP media authorization with real accounts and a fake LAN."""
from pathlib import Path
import shutil
from types import SimpleNamespace
import unittest
from urllib.parse import parse_qs, urlsplit
import test_alexa
from test_alexa_sonos_owned import Renderer, COORDINATOR
from app.alexa_music import NativeMusic
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_owned import OwnedSonosQueues, LEASE_SECONDS
from app.alexa_sonos_owned_media import MEDIA_SECONDS
from app.native_auth import NativeSessions
from app.speaker_queues import SpeakerQueues


class OwnedSonosHTTPTests(test_alexa.AlexaHTTPTests):
    def setUp(self):
        super().setUp()
        integration = self.http.alexa
        integration.auth.now = lambda: self.clock
        integration.playback.now = lambda: self.clock
        self.library.technical = lambda tid: {'duration': 60}
        self.audio = Path(self.directory.name) / 'owned-sonos-fixture.mp3'
        self.audio.write_bytes(b'ID3' + b's' * 253)
        self.library.music = SimpleNamespace(_track_file=lambda tid: ({'mime_type': 'audio/mpeg'}, str(self.audio)))
        self.renderer = Renderer()
        self.rooms = ({'address': '192.168.1.50', 'name': 'A display label', 'coordinator': COORDINATOR},)
        discovery = SimpleNamespace(snapshot=lambda: self.rooms, close=lambda: None)
        self.observer = SonosObserver(integration.playback, test_alexa.CONFIG['origin'], None,
            get=self.renderer.observed, clock=lambda: self.clock, discovery=discovery)
        self.addCleanup(self.observer.close)
        self.bridge = OwnedSonosQueues(integration.playback, self.observer, send=self.renderer.call,
                                       clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)
        integration.sonos = self.observer
        integration.sonos_continuity = self.bridge

    @unittest.skipUnless(shutil.which('ffmpeg'), 'ffmpeg is not installed')
    def test_lossless_catalog_source_is_served_as_decodable_mp3(self):
        super().test_lossless_catalog_source_is_served_as_decodable_mp3()

    @staticmethod
    def path(uri):
        parsed = urlsplit(uri)
        return parsed.path + '?' + parsed.query

    def activate_owned(self):
        # Produce the same signed legacy item and authenticated callback state
        # as ordinary playback; the renderer itself never makes network calls.
        first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = first['url']
        self.play('started', token=first['token'], device_id='http-renderer')
        self.bridge.tick()
        routes = self.bridge.load_routes()
        self.assertEqual(len(routes), 1)
        route = routes[0]
        self.assertEqual(route['mode'], 'active')
        self.assertGreater(route['native'], 0)
        uri = self.renderer.queues[route['native']]['items'][self.renderer.current - 1][0]
        self.assertTrue(urlsplit(uri).path.startswith('/api/v1/alexa/sonos/audio/'))
        return route, uri

    def test_owned_audio_supports_head_ranges_without_renewal_history_or_lan_writes(self):
        route, uri = self.activate_owned()
        path = self.path(uri)
        history = self.a.db.execute('SELECT count(*) FROM history').fetchone()[0]
        expiries = [tuple(row) for row in self.a.db.execute(
            'SELECT digest,expires FROM alexa_sonos_media_links ORDER BY digest')]
        writes = list(self.renderer.calls)
        self.assertEqual(self.request('HEAD', path), (200, b''))
        self.assertEqual(self.last_headers['Content-Type'], 'audio/mpeg')
        self.assertEqual(self.last_headers['Content-Length'], '256')
        self.assertEqual(self.request('GET', path, headers={'Range': 'bytes=0-9'}),
                         (206, self.audio.read_bytes()[:10]))
        self.assertEqual(self.last_headers['Content-Range'], 'bytes 0-9/256')
        self.assertEqual(self.last_headers['Content-Length'], '10')
        self.assertEqual(self.request('HEAD', path, headers={'Range': 'bytes=10-19'}), (206, b''))
        self.assertEqual(self.last_headers['Content-Range'], 'bytes 10-19/256')
        self.assertEqual(self.request('GET', path), (200, self.audio.read_bytes()))
        self.assertEqual(self.renderer.calls, writes)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], history)
        self.assertEqual([tuple(row) for row in self.a.db.execute(
            'SELECT digest,expires FROM alexa_sonos_media_links ORDER BY digest')], expiries)
        self.assertEqual(self.http.active_streams.snapshot()['items'], [])

    def test_owned_audio_immediate_revocation_denies_head_and_range(self):
        route, uri = self.activate_owned()
        path = self.path(uri)
        self.assertEqual(self.request('HEAD', path)[0], 200)
        writes = list(self.renderer.calls)
        NativeSessions(self.a).revoke(self.uid, route['family'])
        self.assertEqual(self.request('HEAD', path), (403, b''))
        self.assertEqual(self.request('GET', path, headers={'Range': 'bytes=0-9'})[0], 403)
        self.assertEqual(self.renderer.calls, writes)
        self.assertEqual(self.http.active_streams.snapshot()['items'], [])

    def test_observed_source_detachment_denies_cached_uri_without_controlling_new_source(self):
        route, uri = self.activate_owned()
        path = self.path(uri)
        self.assertEqual(self.request('HEAD', path)[0], 200)
        writes = list(self.renderer.calls)
        self.renderer.source = 'https://other.example.com/new-selection'
        self.bridge.tick()
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertEqual(self.request('GET', path)[0], 403)
        self.assertEqual(self.request('HEAD', path), (403, b''))
        self.assertEqual(self.renderer.calls, writes)

    def test_observed_owner_context_change_revokes_cached_owned_uri(self):
        route, uri = self.activate_owned()
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
        self.renderer.queues[route['native']]['context'] = 'different-owner-context'
        writes = list(self.renderer.calls)
        self.bridge.tick()
        self.assertEqual(self.request('HEAD', self.path(uri)), (403, b''))
        self.assertEqual(self.renderer.calls, writes)

    def test_expired_link_is_denied_even_with_fresh_owned_lease_and_http_cannot_bypass_it(self):
        route, uri = self.activate_owned()
        token = parse_qs(urlsplit(uri).query)['grant'][0]
        occurrence = route['current']
        self.clock += MEDIA_SECONDS + 1
        # Keep the independently verified lease current without renewing media,
        # so the HTTP denial specifically exercises link expiry.
        route['lease'] = self.clock + LEASE_SECONDS
        self.bridge.save(route)
        self.bridge.lease(self.bridge.user(route), route['queue'], occurrence, fresh=True)
        self.assertEqual(self.bridge.playback.claims(token, 1, 'audio', check_expiry=False, fresh=False)['i'], occurrence)
        path = self.path(uri)
        self.assertEqual(self.request('HEAD', path), (403, b''))
        self.assertEqual(self.request('GET', path)[0], 403)
        for extra in ('&check_expiry=false', '&fresh=false', '&grant=' + token):
            self.assertEqual(self.request('GET', path + extra)[0], 403)

    def test_stale_physical_lease_denies_unexpired_owned_audio(self):
        route, uri = self.activate_owned()
        self.clock += LEASE_SECONDS + 1
        token = parse_qs(urlsplit(uri).query)['grant'][0]
        self.bridge.playback.claims(token, 1, 'audio', fresh=False)
        writes = list(self.renderer.calls)
        self.assertEqual(self.request('HEAD', self.path(uri)), (403, b''))
        self.assertEqual(self.request('GET', self.path(uri))[0], 403)
        self.assertEqual(self.renderer.calls, writes)

    def test_owned_endpoint_rejects_base_queue_signed_tokens_and_opaque_tokens_cannot_cross_protocols(self):
        route, uri = self.activate_owned()
        base = SpeakerQueues(self.http, self.http.alexa.auth, 'alexa-sonos', now=lambda: self.clock)
        signed_uri = base.media_url(self.bridge.user(route), route['queue'], route['current'], 'audio')
        self.assertIn('.', parse_qs(urlsplit(signed_uri).query)['grant'][0])
        self.assertEqual(self.request('HEAD', self.path(signed_uri)), (403, b''))
        self.http.alexa.music = NativeMusic(self.http.alexa, {})
        path = self.path(uri)
        self.assertEqual(self.request('HEAD', path.replace('/alexa/sonos/', '/alexa/', 1)), (403, b''))
        self.assertEqual(self.request('HEAD', path.replace('/alexa/sonos/', '/alexa/music/', 1)), (403, b''))
        self.assertEqual(self.request('HEAD', path), (200, b''))

    def test_closed_owned_queue_denies_media_even_before_lease_expiry(self):
        route, uri = self.activate_owned()
        self.bridge.playback.close(self.bridge.user(route), route['queue'])
        self.assertEqual(self.request('HEAD', self.path(uri)), (403, b''))
        self.assertEqual(self.request('GET', self.path(uri))[0], 403)
