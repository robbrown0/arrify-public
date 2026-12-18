"""Direct routine tasks reuse linked, private channel playback and AudioPlayer."""
import copy
import contextlib
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
from unittest.mock import Mock
from app import alexa_skill, alexa_transport
from test_alexa import CONFIG, Fixture

SKILL = 'amzn1.ask.skill.routine-fixture'


class RoutineTests(Fixture):
    def setUp(self):
        super().setUp()
        access = self.linked()
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'review-channel', 'name': 'Review Channel', 'section': 'channels'}],
            collection_section=lambda slug: 'channels',
            playback_channel_tracks=lambda slug: [1, 2],
            radio_pick=lambda slug, history, candidates: next(tid for tid in candidates if tid not in history[-1:]))
        self.a.db.execute('INSERT OR REPLACE INTO station_preferences VALUES(?,?,?)',
            (self.uid, json.dumps([{'slug': 'review-channel', 'name': 'Review Channel', 'hidden': False}]), 1))
        self.event = {'context': {'System': {
            'application': {'applicationId': SKILL},
            'user': {'accessToken': alexa_transport.envelope(CONFIG['origin'], access)},
            'device': {'deviceId': 'office-show', 'supportedInterfaces': {'AudioPlayer': {}}}}},
            'request': {'type': 'LaunchRequest', 'requestId': 'routine-1',
                'task': {'name': SKILL + '.PlayChannel', 'version': '1', 'input': {'channel': 'Review Channel'}}}}

    def perform(self, server, path, **kwargs):
        self.assertEqual(server, CONFIG['origin'])
        self.assertEqual(path, '/api/v1/alexa/playback')
        try:
            return 200, self.playback.command(kwargs['bearer'], kwargs['data'])
        except ValueError as error:
            return 400, {'error': str(error)}

    def test_task_starts_continuous_channel_and_duplicate_request_is_idempotent(self):
        reply = alexa_skill.handle(self.event, self.perform)['response']
        self.assertEqual([item['type'] for item in reply['directives']], ['AudioPlayer.Play'])
        self.assertNotIn('shouldEndSession', reply)
        item = reply['directives'][0]['audioItem']['stream']
        again = alexa_skill.handle(self.event, self.perform)['response']['directives'][0]['audioItem']['stream']
        self.assertEqual(item, again)
        state = json.loads(self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0])
        self.assertEqual(state['channel'], 'review-channel')
        self.assertEqual(state['control_count'], 1)
        queued = self.playback.command(self.tokens['access_token'], {
            'device_id': 'office-show', 'action': 'nearly_finished', 'token': item['token'], 'request_id': 'buffer-next'})
        self.assertEqual(queued['behavior'], 'ENQUEUE')

    def test_invalid_tasks_cannot_call_the_personal_server(self):
        for change in [None, {}, {'name': SKILL + '.Unknown'}, {'version': '2'},
                       {'name': 'amzn1.ask.skill.other.PlayChannel'},
                       {'input': {}}, {'input': {'channel': '   '}},
                       {'input': {'channel': ['Review Channel']}},
                       {'input': {'channel': 'x' * 101}},
                       {'input': {'channel': 'Review\nChannel'}},
                       {'input': {'channel': 'Review Channel', 'device_id': 'another-room'}}]:
            with self.subTest(change=change):
                event = copy.deepcopy(self.event)
                event['request']['task'] = change if change is None or not change else {**event['request']['task'], **change}
                perform = Mock()
                reply = alexa_skill.handle(event, perform)['response']
                perform.assert_not_called()
                self.assertEqual(reply['directives'][0]['status']['code'], '400')

    def test_unlinked_and_unsupported_devices_cannot_start_a_queue(self):
        for change, code in [('unlinked', '401'), ('unsupported', '400')]:
            with self.subTest(change=change):
                event = copy.deepcopy(self.event)
                if change == 'unlinked':
                    event['context']['System']['user'].clear()
                else:
                    event['context']['System']['device']['supportedInterfaces'].clear()
                perform = Mock()
                reply = alexa_skill.handle(event, perform)['response']
                perform.assert_not_called()
                self.assertEqual(reply['directives'][0]['status']['code'], code)
                if change == 'unlinked':
                    self.assertEqual(reply['card']['type'], 'LinkAccount')

    def test_unknown_channel_returns_task_error_without_playback(self):
        self.event['request']['task']['input']['channel'] = 'Missing Channel'
        reply = alexa_skill.handle(self.event, self.perform)['response']
        self.assertEqual(reply['directives'][0]['status']['code'], '400')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_playback').fetchone()[0], 0)

    def test_native_sonos_completion_and_uncertainty_are_reported_without_audio_directives(self):
        for unconfirmed, code in [(False, '200'), (True, '500')]:
            with self.subTest(unconfirmed=unconfirmed):
                perform = Mock(return_value=(200, {'message': 'Playing Review Channel.',
                    'control_unconfirmed': unconfirmed}))
                reply = alexa_skill.handle(self.event, perform)['response']
                self.assertEqual(reply['directives'], [{'type': 'Tasks.CompleteTask',
                    'status': {'code': code, 'message': 'Playback requested.' if code == '200' else 'Playback could not be started.'}}])
                self.assertNotIn('shouldEndSession', reply)
                self.assertNotIn('reprompt', reply)

    def test_normal_launch_still_welcomes_without_playback(self):
        del self.event['request']['task']
        perform = Mock()
        reply = alexa_skill.handle(self.event, perform)['response']
        perform.assert_not_called()
        self.assertNotIn('directives', reply)
        self.assertFalse(reply['shouldEndSession'])

    def test_transmitted_pending_request_completes_without_claiming_that_audio_is_playing(self):
        perform = Mock(return_value=(200, {'message':'Playback requested.', 'control_pending':True}))
        reply = alexa_skill.handle(self.event, perform)['response']
        self.assertEqual(reply['outputSpeech']['text'], 'Playback requested.')
        self.assertEqual([d['type'] for d in reply['directives']], ['Tasks.CompleteTask'])
        self.assertEqual(reply['directives'][0]['status']['code'], '200')

    def test_generated_package_includes_the_routine_task(self):
        from tools.alexa_package import main
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            with patch('sys.argv', ['alexa_package.py', '--output', folder]), contextlib.redirect_stdout(io.StringIO()):
                main()
            package = Path(folder)/'skill-package'
            generated = json.loads((package/'skill.json').read_text())
            registered = generated['manifest']['apis']['custom']['tasks']
            self.assertEqual(registered, [{'name': 'PlayChannel', 'version': '1'}])
            task = json.loads((package/'tasks/PlayChannel.1.json').read_text())
        example = task['paths']['/PlayChannel']['post']['requestBody']['content']['application/json']['examples']['channel']['value']
        self.event['request']['task']['input'] = example
        reply = alexa_skill.handle(self.event, self.perform)['response']
        self.assertEqual(reply['directives'][0]['type'], 'AudioPlayer.Play')
