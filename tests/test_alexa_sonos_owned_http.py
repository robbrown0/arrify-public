"""Owned Sonos HTTP media authorization with real accounts and a fake LAN."""
from pathlib import Path
import json
import shutil
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit
import test_alexa
from test_alexa_sonos_owned import Renderer, COORDINATOR
from app.alexa_music import NativeMusic
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_owned import OwnedSonosQueues, LEASE_SECONDS
from app.alexa_sonos_owned_media import MEDIA_SECONDS
from app.native_auth import NativeSessions
from app.speaker_queues import SpeakerQueues
from app.alexa_sonos_queue_client import QueueWriteUncertain, READ_ACTIONS
from app import alexa_skill, alexa_transport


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

    def test_authenticated_public_selection_reports_pending_and_same_request_does_not_reinstall(self):
        self.activate_owned()
        elapsed = [0.0]
        def slow(address, action, values, deadline, **kw):
            elapsed[0] += 0.05
            if elapsed[0] >= deadline:
                if action not in READ_ACTIONS:
                    raise QueueWriteUncertain(action)
                raise TimeoutError('Finite fake LAN deadline.')
            return self.renderer.call(address, action, values, deadline, **kw)
        self.bridge.send = slow; self.bridge.monotonic = lambda: elapsed[0]
        headers = {'Authorization': 'Bearer ' + self.tokens['access_token']}
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'same-public-staged-request'}
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        pending = json.loads(raw)
        self.assertEqual(status, 200); self.assertTrue(pending['control_pending'])
        generation = self.bridge.load_routes()[0]['queue']
        writes = list(self.renderer.calls)
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(json.loads(raw), pending)
        self.assertEqual(self.bridge.load_routes()[0]['queue'], generation)
        self.assertEqual(self.renderer.calls, writes)
        # The skill adapter preserves honest pending speech and emits no new
        # AudioPlayer start. This is an offline protocol test, never voice proof.
        event = {'context': {'System': {'user': {'accessToken': alexa_transport.envelope(
            test_alexa.CONFIG['origin'], self.tokens['access_token'])},
            'device': {'deviceId': 'echo-one', 'supportedInterfaces': {'AudioPlayer': {}}}}},
            'request': {'type': 'IntentRequest', 'requestId': data['request_id'],
                'intent': {'name': 'PlaySongIntent', 'slots': {'song': {'value': 'Other song'}}}}}
        answer = alexa_skill.handle(event, lambda *a, **kw: (status, pending))['response']
        self.assertEqual(answer['outputSpeech']['text'], pending['message'])
        self.assertNotIn('directives', answer)
        for _ in range(80):
            route = self.bridge.load_routes()[0]
            if not route.get('preparation'):
                break
            self.bridge.poll(route)
        self.assertEqual(self.bridge.load_routes()[0]['queue'], generation)
        self.assertNotIn('preparation', self.bridge.load_routes()[0])
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertNotIn('control_pending', json.loads(raw))
        self.assertEqual(self.bridge.load_routes()[0]['queue'], generation)
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 1)

    def test_retry_of_initial_public_legacy_play_never_reissues_legacy_uri_after_owned_adoption(self):
        self.initial_public_replay(lost_ack=False)

    def test_initial_public_play_retry_after_lost_selection_ack_never_returns_legacy_uri(self):
        self.initial_public_replay(lost_ack=True)

    def initial_public_replay(self, *, lost_ack):
        headers = {'Authorization': 'Bearer ' + self.tokens['access_token']}
        data = {'action': 'play', 'kind': 'artist', 'query': 'Artist One',
                'device_id': 'echo-one', 'request_id': 'initial-public-legacy-request'}
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        first = json.loads(raw)
        self.assertEqual(status, 200); self.assertIn('play', first)
        # Only the fake receiver applies the real returned AudioPlayer item.
        # This test does not inject a lifecycle event or claim voice acceptance.
        self.renderer.uri = first['play']['url']
        if lost_ack:
            self.renderer.lose = 'SetAVTransportURI'
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'uncertain' if lost_ack else 'active')
        source, writes = self.renderer.source, list(self.renderer.calls)
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        retried = json.loads(raw)
        self.assertEqual(status, 200); self.assertNotIn('play', retried)
        self.assertNotIn('stop', retried)
        self.assertEqual(self.renderer.source, source)
        self.assertEqual(self.renderer.calls, writes)
        self.assertEqual(self.bridge.load_routes()[0]['queue'], route['queue'])

    def pending_replacement(self):
        old, uri = self.activate_owned()
        elapsed = [0.0]
        def slow(address, action, values, deadline, **kw):
            elapsed[0] += 0.05
            if elapsed[0] >= deadline:
                if action not in READ_ACTIONS:
                    raise QueueWriteUncertain(action)
                raise TimeoutError('Finite fake LAN deadline.')
            return self.renderer.call(address, action, values, deadline, **kw)
        self.bridge.send = slow; self.bridge.monotonic = lambda: elapsed[0]
        headers = {'Authorization': 'Bearer ' + self.tokens['access_token']}
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'pending-old-audio-retained'}
        save = self.bridge.save
        def checkpoint(route):
            save(route)
            if route.get('preparation', {}).get('phase') == 'stop':
                self.bridge.local.deadline = elapsed[0]
        self.bridge.save = checkpoint
        try:
            status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        finally:
            self.bridge.save = save
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.assertEqual(self.renderer.source, self.bridge.queue_uri(old))
        return old, uri, headers

    def test_old_public_audio_and_artwork_survive_every_preselection_step_and_cap_pruning(self):
        old, uri, _ = self.pending_replacement()
        user = self.bridge.user(old)
        art = self.bridge.playback.retained_url(user, old['queue'], old['current'], 'artwork')
        for _ in range(80):
            route = self.bridge.load_routes()[0]
            if route.get('preparation', {}).get('irreversible') or not route.get('preparation'):
                break
            self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
            with self.a.transaction():
                self.bridge.playback._prune(user)  # the real MAX_LINKS pruning verifier
            self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
            parsed = urlsplit(art)
            self.bridge.playback.claims(parse_qs(parsed.query)['grant'][0],
                int(parsed.path.rsplit('/', 1)[1]), 'artwork')
            self.bridge.poll(route)
        else:
            self.fail('The bounded staged selection did not reach its physical switch.')
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 1)

    def test_cancel_before_select_restores_old_epoch_and_pause_resume_controls_old_track(self):
        old, uri, headers = self.pending_replacement()
        aborted = self.bridge.load_routes()[0]['queue']
        before = len(self.renderer.calls)
        data = {'action': 'pause', 'device_id': 'echo-one', 'request_id': 'cancel-before-select'}
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertNotIn('control_unconfirmed', json.loads(raw))
        restored = self.bridge.load_routes()[0]
        self.assertEqual((restored['queue'], restored['epoch']), (old['queue'], old['epoch']))
        self.assertEqual(self.renderer.source, self.bridge.queue_uri(old))
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertFalse(any(a == 'Play' for a, _ in self.renderer.calls[before:]))
        closed = json.loads(self.a.db.execute('SELECT state FROM speaker_queues WHERE id=?', (aborted,)).fetchone()[0])
        self.assertTrue(closed['closed'])
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
        data.update(action='resume', request_id='explicit-old-track-resume')
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertNotIn('control_unconfirmed', json.loads(raw))
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(self.renderer.source, self.bridge.queue_uri(old))

    def test_previous_snapshot_is_never_restored_after_foreign_source(self):
        old, uri, _ = self.pending_replacement()
        route = self.bridge.load_routes()[0]
        self.renderer.source = self.renderer.uri = 'https://other.example.com/user-choice'
        before = list(self.renderer.calls)
        self.bridge.poll(route)
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertNotEqual(self.bridge.load_routes()[0]['queue'], old['queue'])
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)
        self.assertEqual(self.renderer.calls, before)

    def test_previous_snapshot_cannot_survive_linked_account_revocation(self):
        old, uri, _ = self.pending_replacement()
        route = self.bridge.load_routes()[0]
        before = list(self.renderer.calls)
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        self.bridge.poll(route)
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)
        self.assertFalse(any(row['queue'] == old['queue'] for row in self.bridge.load_routes()))
        self.assertEqual(self.renderer.calls, before)

    def test_expired_preselection_intent_restores_exact_old_source_without_play(self):
        old, uri, _ = self.pending_replacement()
        before = list(self.renderer.calls)
        count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?', (old['queue'],)).fetchone()[0]
        self.clock += 31
        with self.a.transaction():
            self.bridge.playback._prune(self.bridge.user(old))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?',
                                         (old['queue'],)).fetchone()[0], count)
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
        self.bridge.poll(self.bridge.load_routes()[0])
        self.assertEqual(self.bridge.load_routes()[0]['queue'], old['queue'])
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)

    def test_expired_old_physical_lease_denies_public_fetch_but_retains_trusted_rollback_links(self):
        old, uri, _ = self.pending_replacement()
        count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?', (old['queue'],)).fetchone()[0]
        self.clock += LEASE_SECONDS + 1
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)
        with self.a.transaction():
            self.bridge.playback._prune(self.bridge.user(old))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?',
                                         (old['queue'],)).fetchone()[0], count)
        before = list(self.renderer.calls)
        self.bridge.poll(self.bridge.load_routes()[0])
        self.assertEqual(self.bridge.load_routes()[0]['queue'], old['queue'])
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)

    def old_receiver_action_cancels_replacement(self, action):
        old, uri, _ = self.pending_replacement()
        route = self.bridge.load_routes()[0]
        if action == 'pause':
            self.renderer.state = 'PAUSED_PLAYBACK'
        elif action == 'seek':
            self.renderer.position = 37
        else:
            self.renderer.advance()
        expected_position, expected_track = self.renderer.position, self.renderer.current
        before = list(self.renderer.calls)
        self.bridge.poll(route)
        self.assertEqual(self.renderer.calls, before)
        restored = self.bridge.load_routes()[0]
        self.assertEqual((restored['queue'], restored['epoch']), (old['queue'], old['epoch']))
        self.assertEqual(restored['current'], old['entries'][expected_track - 1]['occurrence'])
        self.assertEqual(restored['offset'], expected_position)
        self.assertEqual(self.renderer.source, self.bridge.queue_uri(old))
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)

    def command_http(self, action, request):
        status, raw = self.request('POST', '/api/v1/alexa/playback',
            {'action': action, 'device_id': 'echo-one', 'request_id': request},
            {'Authorization': 'Bearer ' + self.tokens['access_token']})
        self.assertEqual(status, 200)
        return json.loads(raw)

    def test_receiver_pause_on_old_source_restores_paused_generation_without_play(self):
        self.old_receiver_action_cancels_replacement('pause')

    def test_receiver_seek_position_survives_preselection_cancellation_without_rewind(self):
        self.old_receiver_action_cancels_replacement('seek')

    def test_receiver_next_on_old_source_restores_actual_retained_occurrence(self):
        self.old_receiver_action_cancels_replacement('next')

    def test_detached_replacement_cannot_resurrect_old_epoch_when_its_physical_source_returns(self):
        old, uri, _ = self.pending_replacement()
        route = self.bridge.load_routes()[0]
        self.renderer.source = 'https://other.example.com/user-choice'
        self.bridge.poll(route)
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.renderer.source = self.bridge.queue_uri(old)
        before = list(self.renderer.calls)
        with self.assertRaises(PermissionError):
            self.bridge.rollback_preparation(route)  # stale in-memory pre-detach checkpoint
        self.assertEqual(self.renderer.calls, before)
        for action in ('pause', 'stop', 'resume', 'start_over', 'next', 'previous'):
            with self.subTest(action=action):
                reply = self.command_http(action, 'after-detach-' + action)
                self.assertTrue(reply['control_unconfirmed'])
                self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
                self.assertNotEqual(self.bridge.load_routes()[0]['epoch'], old['epoch'])
                self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)
                self.assertEqual(self.renderer.calls, before)
        status, raw = self.request('POST', '/api/v1/alexa/playback',
            {'action': 'play', 'kind': 'song', 'query': 'Other song', 'device_id': 'echo-one',
             'request_id': 'fresh-selection-after-permanent-detach'},
            {'Authorization': 'Bearer ' + self.tokens['access_token']})
        response = json.loads(raw)
        self.assertEqual(status, 200); self.assertIn('play', response)
        self.renderer.native = None
        self.renderer.source = self.renderer.uri = response['play']['url']
        self.renderer.state = 'PLAYING'
        self.bridge.tick()
        for _ in range(80):
            current = self.bridge.load_routes()[0]
            if not current.get('preparation'):
                break
            self.bridge.poll(current)
        current = self.bridge.load_routes()[0]
        self.assertEqual(current['mode'], 'active')
        self.assertNotEqual(current['epoch'], old['epoch'])
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 403)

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

    def delayed_public_resume(self):
        route, uri = self.activate_owned()
        self.command_http('pause', 'pause-before-delayed-resume')
        def delayed(address, action, values, deadline, **kw):
            reply = self.renderer.call(address, action, values, deadline, **kw)
            if action == 'Play' and self.bridge.load_routes()[0].get('transport_intent'):
                self.renderer.state = 'TRANSITIONING'
            return reply
        self.bridge.send = delayed
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'same-public-resume'}
        headers = {'Authorization': 'Bearer ' + self.tokens['access_token']}
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        return route, uri, data, headers, delayed

    def test_public_delayed_resume_stays_pending_and_media_cannot_settle_it(self):
        _, uri, data, headers, _ = self.delayed_public_resume()
        intent = dict(self.bridge.load_routes()[0]['transport_intent'])
        writes = list(self.renderer.calls)
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.assertEqual(self.renderer.calls, writes)
        self.renderer.state = 'PLAYING'
        self.assertEqual(self.request('HEAD', self.path(uri))[0], 200)
        self.assertEqual(self.request('GET', self.path(uri), headers={'Range': 'bytes=0-15'})[0], 206)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent'], intent)
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertEqual(json.loads(raw), {'message': 'Okay.'})
        self.assertEqual(self.renderer.calls, writes)
        self.assertNotIn('transport_intent', self.bridge.load_routes()[0])

    def test_public_delayed_resume_restart_and_pause_keep_one_transmission(self):
        _, _, data, headers, delayed = self.delayed_public_resume()
        until = self.bridge.load_routes()[0]['transport_intent']['until']
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.http.alexa.playback, self.observer, send=delayed,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close); self.http.alexa.sonos_continuity = self.bridge
        writes = list(self.renderer.calls)
        self.bridge.tick()
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.assertEqual(self.renderer.calls, writes)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent']['until'], until)
        self.assertNotIn('control_unconfirmed', self.command_http('pause', 'new-pause-cancels-old-resume'))
        writes = list(self.renderer.calls)
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertTrue(json.loads(raw)['control_unconfirmed']); self.assertEqual(status, 200)
        self.assertEqual(self.renderer.calls, writes); self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')

    def test_public_delayed_resume_deadline_never_extends_after_duplicate_requests(self):
        _, _, data, headers, _ = self.delayed_public_resume()
        intent = self.bridge.load_routes()[0]['transport_intent']; writes = list(self.renderer.calls)
        self.clock = intent['until'] + 1
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_unconfirmed'])
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertTrue(json.loads(raw)['control_unconfirmed']); self.assertEqual(status, 200)
        self.assertEqual(self.renderer.calls, writes)

    def delayed_public_preparation(self):
        self.activate_owned()
        def delayed(address, action, values, deadline, **kw):
            reply = self.renderer.call(address, action, values, deadline, **kw)
            if action == 'Play' and self.bridge.load_routes()[0].get('transport_intent', {}).get('preparing'):
                self.renderer.state = 'TRANSITIONING'
            return reply
        self.bridge.send = delayed
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song', 'device_id': 'echo-one',
                'request_id': 'same-delayed-preparation'}
        headers = {'Authorization': 'Bearer ' + self.tokens['access_token']}
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.assertFalse(self.bridge.load_routes()[0]['setup_complete'])
        return data, headers, delayed

    def test_public_preparation_play_survives_restart_pending_without_play_or_seek_replay(self):
        data, headers, delayed = self.delayed_public_preparation()
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.http.alexa.playback, self.observer, send=delayed,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close); self.http.alexa.sonos_continuity = self.bridge
        writes = list(self.renderer.calls); self.bridge.tick()
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.assertEqual(self.renderer.calls, writes)
        self.renderer.state = 'PLAYING'; self.bridge.tick()
        self.assertTrue(self.bridge.load_routes()[0]['setup_complete'])
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertNotIn('control_pending', json.loads(raw))
        self.assertEqual(self.renderer.calls, writes)

    def test_public_internal_preparation_goal_stays_pending_until_setup_commit(self):
        data, headers, _ = self.delayed_public_preparation()
        self.renderer.state = 'PLAYING'; save = self.bridge.save
        def checkpoint(route):
            save(route)
            if route.get('transport_intent', {}).get('goal_confirmed') and not route['setup_complete']:
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', checkpoint): self.bridge.tick()
        self.assertFalse(self.bridge.load_routes()[0]['setup_complete'])
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_pending'])
        self.bridge.tick()
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertNotIn('control_pending', json.loads(raw))
        self.assertTrue(self.bridge.load_routes()[0]['setup_complete'])

    def test_public_pause_cancels_preparation_play_and_old_id_cannot_restart_it(self):
        data, headers, _ = self.delayed_public_preparation()
        self.assertNotIn('control_unconfirmed', self.command_http('pause', 'cancel-preparation-play'))
        writes = list(self.renderer.calls); self.bridge.tick()
        status, raw = self.request('POST', '/api/v1/alexa/playback', data, headers)
        self.assertEqual(status, 200); self.assertTrue(json.loads(raw)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, writes); self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
