import json
import time
import unittest
from unittest.mock import Mock, patch
from app.native_auth import NativeError
from app.live_activity import APNs
from tests.test_remote_media import RemoteMediaTests

class ReliabilityTests(RemoteMediaTests):
    def seek(self, **changes):
        return dict(action='control',command='seek',position='40',trackID='1',playID='4',epoch='3',kind='music',sessionID='',**self.proof('seek')) | changes

    def test_seek_fences_item_play_identity_and_epoch(self):
        self.bind(); self.service.listening.command=Mock(return_value=self.state)
        for changes in ({'trackID':'2'}, {'playID':'5'}, {'epoch':'4'}):
            with self.assertRaises(NativeError): self.remote.dispatch(self.grant,self.seek(**changes))
        self.service.listening.command.assert_not_called()
        self.remote.dispatch(self.grant,self.seek(position='999'))
        sent=self.service.listening.command.call_args.args[1]
        self.assertEqual(sent['position'],200)
        self.assertEqual(sent['expected_current'],1)
        self.assertEqual(sent['expected_revision'],7)

    def test_seek_rejects_nonfinite_and_unknown_duration(self):
        self.bind(); self.service.listening.command=Mock(return_value=self.state)
        for position in ('nan','inf','-inf','wat',True,None):
            with self.assertRaises(NativeError): self.remote.dispatch(self.grant,self.seek(position=position))
        self.state['listening']['duration']=0
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,self.seek())
        self.service.listening.command.assert_not_called()

    def test_replayed_seek_cannot_execute_twice(self):
        self.bind(); self.service.listening.command=Mock(return_value=self.state)
        data=self.seek(); self.remote.dispatch(self.grant,data)
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,data)
        self.service.listening.command.assert_called_once()

    def test_rotation_sends_new_token_even_when_state_unchanged(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        self.remote.tick()
        self.remote.dispatch(self.grant,dict(action='register',token='b'*64,**self.proof('status')))
        self.remote.tick()
        self.assertEqual([call[0][0] for call in self.calls],['a'*64,'b'*64])

    def test_old_token_failure_cannot_delete_rotated_subscription(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        def send(*args,**kwargs):
            self.remote.dispatch(self.grant,dict(action='register',token='b'*64,**self.proof('status')))
            return 410,''
        self.service.sender.send=send
        self.remote.tick()
        self.assertEqual(self.a.db.execute('SELECT token FROM remote_media_sessions').fetchone()[0],'b'*64)

    def test_expired_push_response_cannot_delete_freshly_verified_session(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        self.a.db.execute('UPDATE remote_media_sessions SET verified_until=?',(int(time.time())-1,))
        def send(*args,**kwargs):
            self.assertEqual(args[1]['aps']['event'],'end')
            self.remote.dispatch(self.grant,dict(action='read',**self.proof('status')))
            return 200,''
        self.service.sender.send=send
        self.remote.tick()
        row=self.a.db.execute('SELECT verified_until FROM remote_media_sessions').fetchone()
        self.assertIsNotNone(row)
        self.assertGreater(row[0],time.time())

    def test_cleanup_without_token_cannot_delete_concurrent_verified_registration(self):
        self.bind()
        self.a.db.execute('UPDATE remote_media_sessions SET verified_until=?',(int(time.time())-1,))
        current=self.remote._current
        def renew(row, **options):
            result=current(row, **options)
            self.remote._current=current
            self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
            return result
        self.remote._current=renew
        self.remote.tick()
        row=self.a.db.execute('SELECT token,verified_until FROM remote_media_sessions').fetchone()
        self.assertIsNotNone(row)
        self.assertEqual(row[0],'a'*64)
        self.assertGreater(row[1],time.time())

    def test_push_does_not_renew_verification(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        expiry=self.a.db.execute('SELECT verified_until FROM remote_media_sessions').fetchone()[0]
        self.remote.tick()
        self.assertEqual(self.a.db.execute('SELECT verified_until FROM remote_media_sessions').fetchone()[0],expiry)
        self.assertEqual(self.calls[0][0][1]['aps']['attributes']['verifiedUntil'],expiry)

    def test_transport_failure_backs_off_without_changing_grant(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        self.service.sender.send=Mock(side_effect=OSError('unavailable'))
        self.remote.tick()
        self.assertGreater(self.service.retry_after,time.time())
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM remote_media_sessions').fetchone()[0],1)

class EnvironmentTests(unittest.TestCase):
    def test_nowplaying_always_uses_production_liveactivity_uses_configuration(self):
        sender=APNs.__new__(APNs)
        sender.config={'environment':'sandbox'};sender.jwt='test';sender.issued=int(time.time())
        with patch('app.live_activity.subprocess.run',return_value=Mock(stdout=b'{}\n200')) as run:
            sender.send('a'*64,{},'test',push_type='nowplaying')
            self.assertIn('https://api.push.apple.com/',run.call_args.kwargs['input'].decode())
            sender.send('a'*64,{},'test',push_type='liveactivity')
            self.assertIn('https://api.sandbox.push.apple.com/',run.call_args.kwargs['input'].decode())
