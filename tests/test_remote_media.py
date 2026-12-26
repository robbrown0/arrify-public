import hashlib
import hmac
import json
import time
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch
from app.activity_artwork import ActivityArtwork
from app.artwork_reads import ArtworkReads
from tests import test_live_activity
from app.native_auth import NativeError


class RemoteMediaTests(unittest.TestCase):
    setUp = test_live_activity.LiveActivityTests.setUp

    def test_challenge_never_requests_decorative_artwork(self):
        self.bind()
        self.service.artwork = SimpleNamespace(cached=Mock(side_effect=AssertionError('Challenge requested decoration')))
        result = self.remote.dispatch(self.grant, dict(action='challenge', purpose='status'))
        self.assertIn('nonce', result)
        self.service.artwork.cached.assert_not_called()

    def test_stalled_artwork_cannot_block_identity_commands_or_revocation(self):
        self.bind()
        entered, release, finished = threading.Event(), threading.Event(), threading.Event()
        def stalled(_):
            entered.set(); release.wait(3)
            finished.set()
            return ('image/svg+xml', b'', 'fallback')
        self.service.artwork = ActivityArtwork(SimpleNamespace(artwork_version=lambda _: 'v1', artwork=stalled))
        reads = ArtworkReads(workers=1, capacity=4, timeout=0)
        with patch.object(ActivityArtwork, '_workers', reads):
            try:
                result = self.remote.dispatch(self.grant, dict(action='register', token='a'*64, **self.proof('status')))
                self.assertIsNone(result['artwork'])
                self.assertTrue(entered.wait(1))
                self.assertFalse(finished.is_set(), 'Registration must finish before the artwork worker')
                # Work is deliberately still held. Both a real identity lookup
                # and the atomic proof/command path must finish before release.
                self.assertEqual(self.a.identity(self.login['access_token'], 'native')['id'], self.uid)
                self.service.listening.command = Mock(return_value=self.state)
                result = self.remote.dispatch(self.grant, dict(action='control', command='next', **self.proof('next')))
                self.service.listening.command.assert_called_once()
                self.assertEqual(result['owner'], 'player')
                self.remote.tick()
                self.assertEqual(len(self.calls), 1)
                self.auth.revoke(self.uid, self.login['session_id'])
                with self.assertRaises(NativeError):
                    self.remote.dispatch(self.grant, dict(action='challenge', purpose='status'))
                self.remote.tick()
                self.assertEqual(len(self.calls), 1, 'Deferred decoration cannot resurrect a revoked grant')
                self.assertFalse(release.is_set())
                self.assertFalse(finished.is_set(), 'Control/authentication work must not wait for artwork')
            finally:
                release.set(); reads.queue.join()

    def bind(self):
        self.state['listening'].update(epoch=3,revision=7,duration=200,play_id=4,seek_intent=0)
        self.state.update(position=32)
        self.state['track'].update(id=1,album='Album')
        owner=self.auth.login({'username':'listener','password':'long-test-password','device_name':'Player'})
        self.presence=self.service.local_presence
        self.presence.acquired(self.uid,owner['access_token'],{}, {'owner_device_id':'player','owner_epoch':3},{'device_id':'player'})
        self.presence.dispatch(self.uid,owner['access_token'],dict(action='publish',owner_device_id='player',owner_epoch=3,service='12'*16,secret='ab'*32),self.state['listening'])
        self.remote=self.service.remote_media
        proof=self.proof('status')
        self.grant=self.remote.create(self.uid,self.login['access_token'],dict(id='session-one',owner_device_id='player',owner_epoch=3,**proof))['grant']
        self.service.sender=SimpleNamespace(send=lambda *args,**kwargs:self.calls.append((args,kwargs)) or (200,''))

    def proof(self,purpose):
        challenge=self.presence.challenge(self.uid,self.login['session_id'],'player',3,purpose)
        return dict(nonce=challenge['nonce'],proof=hmac.new(bytes.fromhex('ab'*32),challenge['nonce'].encode(),hashlib.sha256).hexdigest())

    def test_scoped_grant_requires_real_one_use_lan_proof_for_every_command(self):
        self.bind(); self.service.listening.command=Mock(return_value=self.state)
        data=dict(action='control',command='next',**self.proof('next'))
        result=self.remote.dispatch(self.grant,data)
        self.assertEqual(result['position'],32)
        self.assertEqual(self.service.listening.command.call_args.args[1]['expected_revision'],7)
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,data)
        self.service.listening.command.assert_called_once()
        for command in ('takeover','play','seek','queue_jump'):
            with self.assertRaises(NativeError): self.remote.dispatch(self.grant,dict(action='control',command=command,nonce='x',proof='x'))
        self.service.listening.command.assert_called_once()

    def test_registration_and_reads_reject_missing_lan_proof(self):
        self.bind()
        for action in ('read','register'):
            data=dict(action=action,nonce='fake',proof='fake')
            if action=='register': data['token']='a'*64
            with self.assertRaises(NativeError): self.remote.dispatch(self.grant,data)
        with self.assertRaises(NativeError): self.remote.create(self.uid,self.login['access_token'],dict(id='bad',owner_device_id='player',owner_epoch=3,nonce='fake',proof='fake'))

    def test_remote_display_year_does_not_change_title_or_play_identity(self):
        self.bind()
        self.state['track']['release_year'] = 1985
        first = self.remote.dispatch(self.grant, dict(action='read', **self.proof('status')))
        self.assertEqual(first['title'], 'Song (1985)')
        self.assertEqual(self.state['track']['title'], 'Song')
        del self.state['track']['release_year']
        second = self.remote.dispatch(self.grant, dict(action='read', **self.proof('status')))
        self.assertEqual(second['title'], 'Song')
        self.assertEqual(first['playID'], second['playID'])

    def test_verified_read_preserves_changed_owner_output_without_track_change(self):
        self.bind()
        self.state['listening']['output']='AirPlay'
        first=self.remote.dispatch(self.grant,dict(action='read',**self.proof('status')))
        self.state['listening']['output']='Living Room'
        second=self.remote.dispatch(self.grant,dict(action='read',**self.proof('status')))
        self.assertEqual(first['destination'],'AirPlay')
        self.assertEqual(second['destination'],'Living Room')
        self.assertEqual(first['trackID'],second['trackID'])
        self.assertEqual(first['owner'],second['owner'])
        self.assertEqual(first['epoch'],second['epoch'])

    def test_revocation_expiry_and_owner_epoch_fence_extension(self):
        self.bind()
        self.state['listening']['epoch']=4
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,dict(action='challenge',purpose='status'))
        self.state['listening']['epoch']=3
        self.a.db.execute('UPDATE remote_media_sessions SET expires=?',(int(time.time())-1,))
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,dict(action='challenge',purpose='status'))
        self.a.db.execute('UPDATE remote_media_sessions SET expires=?',(int(time.time())+1000,))
        self.auth.revoke(self.uid,self.login['session_id'])
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,dict(action='challenge',purpose='status'))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM remote_media_sessions').fetchone()[0],0)

    def test_native_push_has_correct_topic_state_and_ends_without_presence(self):
        self.bind()
        self.remote.dispatch(self.grant,dict(action='register',token='a'*64,**self.proof('status')))
        self.remote.tick(); self.remote.tick()
        self.assertEqual(len(self.calls),1)
        args,kwargs=self.calls[0]
        self.assertEqual(kwargs,{'push_type':'nowplaying'})
        attributes=args[1]['aps']['attributes']
        self.assertEqual(attributes['id'],'session-one')
        self.assertEqual(attributes['trackID'],'1')
        self.assertNotIn(self.grant,json.dumps(args[1]))
        self.assertNotIn('refresh',json.dumps(args[1]))
        self.assertEqual(attributes['duration'],200)
        self.state['listening']['seek_intent']=1;self.state['position']=80
        self.remote.tick(); self.assertEqual(len(self.calls),2)
        self.a.db.execute('UPDATE remote_media_sessions SET verified_until=?',(int(time.time())-1,))
        self.remote.tick()
        self.assertEqual(self.calls[-1][0][1]['aps']['event'],'end')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM remote_media_sessions').fetchone()[0],0)

    def test_grant_does_not_authorize_any_account_operation(self):
        self.bind()
        for action in ('refresh','download','login','publish','takeover'):
            with self.assertRaises(NativeError): self.remote.dispatch(self.grant,{'action':action})
        self.assertIsNone(self.a.db.execute('SELECT 1 FROM native_access WHERE digest=?',(self.a.digest(self.grant),)).fetchone())
        self.remote.dispatch(self.grant,{'action':'end'})
        with self.assertRaises(NativeError): self.remote.dispatch(self.grant,{'action':'challenge','purpose':'status'})
