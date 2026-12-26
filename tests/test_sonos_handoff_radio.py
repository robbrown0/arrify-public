"""Scoped native channel windows preserve the initial song and account fences."""
import json
from types import SimpleNamespace
from unittest.mock import patch
from xml.etree import ElementTree as E

from app.native_auth import NativeSessions
from app.sonos_service import NS
from test_sonos_radio import SonosRadioFixture
from test_sonos_service import request


class HandoffRadioTests(SonosRadioFixture):
    def setUp(self):
        super().setUp()
        self.s.alexa = SimpleNamespace(playback=self.playback)
        self.linked()
        self.legacy_user = self.auth.identity(self.tokens['access_token'])
        self.ident = 'a' * 32
        self.scoped = self.service.object_id('alexa-program', self.ident)
        evidence = json.dumps({'track': 2, 'position': 2, 'position_at': self.clock})
        self.a.db.execute('INSERT INTO sonos_program_handoffs VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
            (self.ident, self.legacy_user['family'], 'fixture-device', 'fixture-request', self.uid,
             self.user['family'], self.a.digest(self.household), self.container, 'fixture-coordinator',
             self.clock, self.clock + 86400, self.clock + 30, 'uri_sent', evidence))

    def start(self, queue):
        context = self.radio.context(self.user, queue, {'contextVersion': '', 'queueVersion': ''})
        params = {'reason': 'load', 'isExplicit': 'true', 'itemId': '',
                  'contextVersion': context['contextVersion'], 'upcomingWindowSize': '2'}
        return params, self.radio.window(self.user, queue, params)

    def test_handoff_starts_the_actual_current_recording_and_continues_the_channel(self):
        with patch.object(self.radio.selector, 'select_channel', side_effect=AssertionError('Must preserve current song')):
            queue = self.radio.session(self.user, self.scoped, 'handoff')
        params, first = self.start(queue)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared').fetchone()[0], 0)
        self.assertEqual(self.service.unpack(first['items'][0]['track']['id']['objectId']), ('track', '2'))
        self.assertEqual(first['windowPlayhead'], {'itemId': first['items'][0]['id'], 'positionMillis': 2000})
        self.assertEqual(self.radio.window(self.user, queue, params), first)
        self.assertFalse(first['includesEndOfQueue'])
        second = self.radio.window(self.user, queue, {'itemId': first['items'][1]['id'], 'upcomingWindowSize': '1'})
        self.assertNotIn('windowPlayhead', second)
        self.assertEqual(self.service.unpack(second['items'][0]['track']['id']['objectId']), ('track', '3'))
        self.assertEqual(self.radio.context(self.user, queue)['container']['id']['objectId'], self.scoped)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_alexa_origin_stays_in_programme_without_duplicating_track_titles(self):
        scoped_queue = self.radio.session(self.user, self.scoped, 'alexa-origin')
        _, scoped = self.start(scoped_queue)
        direct_queue = self.radio.session(self.user, self.container, 'direct-origin')
        _, direct = self.start(direct_queue)
        self.assertTrue(self.radio.context(self.user, scoped_queue)['container']['name'].endswith(' · via Alexa'))
        self.assertFalse(self.radio.context(self.user, direct_queue)['container']['name'].endswith(' · via Alexa'))
        for item in scoped['items']:
            tid = int(self.service.unpack(item['track']['id']['objectId'])[1])
            canonical = self.service.track(self.user, tid)
            self.assertEqual(item['track']['name'], canonical['title'])
            self.assertEqual(item['track']['artist']['name'], canonical['trackMetadata']['artist'])
            self.assertEqual(item['track']['album']['name'], canonical['trackMetadata']['album'])
            self.assertNotIn('via Alexa', canonical['title'])
        for item in direct['items']:
            tid = int(self.service.unpack(item['track']['id']['objectId'])[1])
            self.assertEqual(item['track']['name'], self.service.track(self.user, tid)['title'])
        again = self.radio.window(self.user, scoped_queue, {'itemId': scoped['items'][0]['id'], 'upcomingWindowSize': '2'})
        self.assertEqual(again['items'], scoped['items'])

    def test_origin_presentation_refreshes_only_scoped_windows_without_reordering(self):
        scoped_queue = self.radio.session(self.user, self.scoped, 'alexa-origin-version')
        _, before = self.start(scoped_queue)
        direct_queue = self.radio.session(self.user, self.container, 'direct-origin-version')
        self.start(direct_queue)
        direct_version = self.radio.versions(self.user, direct_queue)
        with patch('app.sonos_radio.ALEXA_PRESENTATION_REVISION', 3):
            changed = self.radio.window(self.user, scoped_queue, {'itemId': before['items'][0]['id'], 'upcomingWindowSize': '2'})
            self.assertEqual(self.radio.versions(self.user, direct_queue), direct_version)
        self.assertNotEqual(changed['queueVersion'], before['queueVersion'])
        self.assertEqual(changed['contextVersion'], before['contextVersion'])
        self.assertEqual([x['id'] for x in changed['items']], [x['id'] for x in before['items']])
        self.assertEqual([x['track']['id'] for x in changed['items']], [x['track']['id'] for x in before['items']])

    def test_cached_session_survives_initial_admission_but_cannot_start_another(self):
        queue = self.radio.session(self.user, self.scoped, 'handoff')
        self.start(queue)
        self.clock += 31
        self.assertEqual(self.radio.session(self.user, self.scoped, 'handoff'), queue)
        self.assertNotIn('windowPlayhead', self.radio.window(self.user, queue, {}))
        with self.assertRaises(LookupError):
            self.radio.session(self.user, self.scoped, 'another-playback')

    def test_family_rejection_precedes_cached_lookup_and_every_queue_endpoint(self):
        queue = self.radio.session(self.user, self.scoped, 'handoff')
        self.start(queue)
        NativeSessions(self.a).revoke(self.uid, self.legacy_user['family'])
        for call in (lambda: self.radio.session(self.user, self.scoped, 'handoff'),
                     lambda: self.radio.context(self.user, queue),
                     lambda: self.radio.versions(self.user, queue),
                     lambda: self.radio.window(self.user, queue, {}),
                     lambda: self.radio.report(self.user, queue, {'items': []})):
            with self.assertRaises(PermissionError):
                call()

    def test_wrong_native_family_hidden_channel_and_fixed_expiry_reject_the_program(self):
        with self.assertRaises(PermissionError):
            self.radio.session({'id': self.uid, 'family': 'foreign-family'}, self.scoped, 'handoff')
        with patch.object(self.radio, 'channels', return_value=[]), self.assertRaises(LookupError):
            self.radio.session(self.user, self.scoped, 'handoff')
        queue = self.radio.session(self.user, self.scoped, 'handoff')
        self.clock += 86401
        with self.assertRaises(PermissionError):
            self.radio.session(self.user, self.scoped, 'handoff')

    def test_smapi_program_metadata_keeps_the_scoped_identifier(self):
        credentials = {'token': self.credentials['authToken'], 'householdId': self.household}
        for action in ('getMediaMetadata', 'getExtendedMetadata'):
            status, raw = self.service.dispatch(request(action, {'id': self.scoped}, credentials), NS + '#' + action)
            self.assertEqual(status, 200)
            self.assertIn(self.scoped.encode(), raw)
            self.assertIn(b'The Spectrum', raw)

    def test_audio_format_describes_delivery_for_direct_and_alexa_started_channels(self):
        credentials = {'token': self.credentials['authToken'], 'householdId': self.household}
        for source in self.library.tracks.values():
            source['quality'] = 'Lossless'
        for ident in (self.container, self.scoped):
            status, raw = self.service.dispatch(request('getExtendedMetadata', {'id': ident}, credentials),
                                              NS + '#getExtendedMetadata')
            self.assertEqual(status, 200)
            root = E.fromstring(raw)
            related = root.find('.//{' + NS + '}relatedText')
            self.assertEqual(related.findtext('{' + NS + '}id'), ident)
            self.assertEqual(related.findtext('{' + NS + '}type'), 'ARRIFY_AUDIO_FORMAT')
            args = {'id': ident, 'type': 'ARRIFY_AUDIO_FORMAT'}
            status, raw = self.service.dispatch(request('getExtendedMetadataText', args, credentials),
                                              NS + '#getExtendedMetadataText')
            self.assertEqual(status, 200)
            self.assertEqual(E.fromstring(raw).findtext('.//{' + NS + '}getExtendedMetadataTextResult'),
                             'Audio format: MP3')
        NativeSessions(self.a).revoke(self.uid, self.legacy_user['family'])
        for action in ('getExtendedMetadata', 'getExtendedMetadataText'):
            status, raw = self.service.dispatch(request(action,
                {'id': self.scoped, 'type': 'ARRIFY_AUDIO_FORMAT'}, credentials), NS + '#' + action)
            self.assertEqual(status, 500)
            self.assertNotIn(b'Audio format: MP3', raw)
