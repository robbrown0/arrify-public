import copy
import base64
import hashlib
import hmac
import threading
import time
import unittest

from app.audiobook_provider import BookError
from app.local_presence import LocalPresence
from app.native_auth import NativeSessions, NativeError
from app.remote_audiobooks import RemoteAudiobooks
from app.live_activity import LiveActivities
from types import SimpleNamespace
from tests import test_audiobooks


class RemoteAudiobookTests(unittest.TestCase):
    def setUp(self):
        test_audiobooks.AudiobookTests.setUp(self)
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.a.db.close)
        self.addCleanup(self.books.close)
        self.auth = NativeSessions(self.a)
        self.owner = self.auth.login({'username':'readerone', 'password':'a-strong-password', 'device_name':'iPad'})
        self.controller = self.auth.login({'username':'readerone', 'password':'a-strong-password', 'device_name':'iPhone'})
        self.uid = self.a.identity(self.owner['access_token'], 'native')['id']
        self.manifest = self.books.begin(self.uid, dict(book_id='book-one', device_id=self.device,
            request_id='one', music_revision=self.listening.state(self.uid)['listening']['revision']),
            self.owner['access_token'], 'native')
        self.clock = [time.time()]
        self.presence = LocalPresence(self.a)
        self.adapter = RemoteAudiobooks(self.books, self.presence, now=lambda:self.clock[0])
        self.adapter.POLL_SECONDS = 0
        self.sequence = 0
        self.service = LiveActivities(self.a,self.listening,self.tmp.name,
            sender=SimpleNamespace(send=lambda *args,**kwargs:(200,'')),start_worker=False)
        self.addCleanup(self.service.close)
        self.adapter.presence = self.service.local_presence
        self.service.remote_media.books = self.adapter
        self.grant = None

    def body(self, **changes):
        self.sequence += 1
        return dict(action='poll', lease=self.manifest['lease'], device_id=self.device, book_id='book-one',
                    music_epoch=self.manifest['music_epoch'], music_intent=self.manifest['music_intent'],
                    sequence=self.sequence, position=30, playing=True, rate=1.5, back_seconds=30, forward_seconds=30, **changes)

    def publish(self, changes=None):
        body = self.body()
        body.update(changes or {})
        return self.adapter.dispatch(self.uid, self.owner['access_token'], body)

    def identity(self):
        identity = {k:self.adapter.current(self.uid)[k] for k in ('owner', 'epoch', 'sessionID', 'trackID')}
        if self.grant is None:
            with self.a.lock:
                self.adapter.presence.dispatch(self.uid,self.owner['access_token'],dict(action='publish',
                    owner_device_id=self.device,owner_epoch=self.manifest['music_epoch'],service='12'*16,secret='ab'*32),
                    self.listening.state(self.uid)['listening'])
            self.grant = self.service.remote_media.create(self.uid,self.controller['access_token'],dict(id='remote-book',
                owner_device_id=self.device,owner_epoch=identity['epoch'],kind='audiobook',
                session_id=identity['sessionID'],transport='nowplaying',**self.proof('status')))['grant']
        return dict(identity,controllerFamily=self.controller['session_id'],controlSession='remote-book')

    def test_capabilities_require_fresh_online_owner_and_rate_projects_progress(self):
        self.assertIsNone(self.adapter.current(self.uid))
        self.publish()
        self.clock[0] += 4
        state = self.adapter.current(self.uid)
        self.assertEqual(state['position'], 36)
        self.assertEqual(state['kind'], 'audiobook')
        self.assertNotIn(self.manifest['lease'], str(state))
        self.assertEqual(state['timestamp'], self.clock[0])
        self.clock[0] += 32
        self.assertIsNone(self.adapter.current(self.uid))

    def test_another_family_cannot_publish_or_claim_owner_lan_binding(self):
        with self.assertRaises(BookError):
            self.adapter.dispatch(self.uid, self.controller['access_token'], self.body())
        self.assertIsNone(self.a.db.execute('SELECT 1 FROM native_output_sessions').fetchone())
        self.publish()
        row = self.a.db.execute('SELECT family FROM native_output_sessions').fetchone()
        self.assertEqual(row[0], self.owner['session_id'])

    def test_stale_updates_do_not_renew_or_regress_state(self):
        data = self.body()
        self.adapter.dispatch(self.uid, self.owner['access_token'], data)
        self.clock[0] += 10
        with self.assertRaises(BookError): self.adapter.dispatch(self.uid, self.owner['access_token'], data)
        self.assertEqual(self.adapter.current(self.uid)['position'],45)
        self.clock[0] += 26
        self.assertIsNone(self.adapter.current(self.uid))
        with self.assertRaises(BookError): self.adapter.dispatch(self.uid,self.owner['access_token'],data)
        self.assertIsNone(self.adapter.current(self.uid))

    def test_lost_command_response_is_not_redelivered(self):
        self.publish()
        identity = self.identity()
        key = self.adapter.enqueue(self.uid, identity, 'back')
        response = self.publish()['command']
        self.assertEqual(response['id'], key)
        self.assertEqual(response['action'], 'back')
        self.assertNotIn(self.manifest['lease'], str(response))
        self.assertIsNone(self.publish()['command'])
        self.clock[0] += 9
        self.assertEqual(self.adapter.receipt(self.uid, key, identity)['status'], 'expired')

    def test_acknowledgement_required_for_success_and_one_command_at_a_time(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid, identity, 'seek', 80)
        self.assertEqual(self.adapter.receipt(self.uid, key, identity)['status'], 'pending')
        with self.assertRaises(NativeError): self.adapter.enqueue(self.uid, identity, 'pause')
        self.publish()
        self.publish(dict(action='claim',command_id=key))
        self.publish(dict(action='ack', command_id=key, succeeded=True, position=80))
        self.assertEqual(self.adapter.receipt(self.uid, key, identity)['status'], 'succeeded')
        self.assertEqual(self.adapter.current(self.uid)['position'],80)

    def test_failed_owner_action_is_reported_and_never_automatically_reissued(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid, identity, 'resume')
        self.publish()
        self.publish(dict(action='claim',command_id=key))
        self.publish(dict(action='ack', command_id=key, succeeded=False, playing=False))
        self.assertEqual(self.adapter.receipt(self.uid, key, identity)['status'],'failed')
        self.assertIsNone(self.publish()['command'])

    def test_command_identity_and_finite_values_are_enforced(self):
        self.publish(); identity = self.identity()
        for key in ('owner','epoch','sessionID','trackID'):
            bad = {**identity, key:'changed'}
            with self.assertRaises(NativeError): self.adapter.enqueue(self.uid, bad, 'seek', 40)
        for value in (float('nan'), float('inf'), True, '40', None):
            with self.assertRaises(NativeError): self.adapter.enqueue(self.uid, identity, 'seek', value)
        for command in ('next','previous','takeover','play','queue_jump'):
            with self.assertRaises(NativeError): self.adapter.enqueue(self.uid, identity, command)
        for value in (0.1, 3.1):
            with self.assertRaises(NativeError): self.adapter.enqueue(self.uid, identity, 'rate', value)
        key = self.adapter.enqueue(self.uid, identity, 'seek', 10000)
        self.assertEqual(self.publish()['command']['value'], self.manifest['book']['duration'])
        self.assertEqual(self.adapter.receipt(self.uid,key,identity)['status'],'pending')

    def test_preferences_and_paused_projection_preserve_existing_behavior(self):
        self.books.set_preferences(self.uid, dict(back_seconds=10, forward_seconds=60))
        self.publish(dict(playing=False, rate=2, back_seconds=10, forward_seconds=60))
        self.clock[0] += 8
        state = self.adapter.current(self.uid)
        self.assertEqual((state['backInterval'],state['forwardInterval']), (10,60))
        self.assertEqual(state['position'],30)
        with self.assertRaises(NativeError): self.adapter.enqueue(self.uid,self.identity(),'back',999)

    def test_book_switch_and_music_takeover_invalidate_old_controls(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid, identity, 'pause')
        self.books.begin(self.uid, dict(book_id='book-two', device_id=self.device, request_id='two',
            music_revision=self.listening.state(self.uid)['listening']['revision']), self.owner['access_token'],'native')
        self.assertIsNone(self.adapter.current(self.uid))
        self.assertEqual(self.adapter.receipt(self.uid,key,identity)['status'],'expired')
        with self.assertRaises(BookError): self.publish()
        with self.assertRaises(NativeError): self.adapter.enqueue(self.uid,identity,'resume')

    def test_owner_revocation_removes_capability_even_before_heartbeat_expiry(self):
        self.publish()
        self.auth.revoke(self.uid,self.owner['session_id'])
        self.assertIsNone(self.adapter.current(self.uid))

    def test_another_account_cannot_publish_enqueue_or_read_command_receipts(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid,identity,'pause')
        other = self.auth.login({'username':'readertwo','password':'a-strong-password','device_name':'Other'})
        uid = self.a.identity(other['access_token'],'native')['id']
        with self.assertRaises(BookError): self.adapter.dispatch(uid,other['access_token'],self.body())
        with self.assertRaises(NativeError): self.adapter.enqueue(uid,identity,'pause')
        with self.assertRaises(NativeError): self.adapter.receipt(uid,key,identity)

    def test_offline_download_grant_is_not_an_online_owner_lease(self):
        download = self.books.download(self.uid,dict(book_id='book-one'),self.owner['access_token'],'native')
        with self.assertRaises(BookError): self.publish(dict(lease=download['lease']))
        self.assertIsNone(self.adapter.current(self.uid))

    def test_mailbox_does_not_mutate_book_progress_queue_or_music_state(self):
        before = copy.deepcopy(self.books.read('state',self.uid))
        music = copy.deepcopy(self.listening.state(self.uid)['listening'])
        self.publish(); key = self.adapter.enqueue(self.uid,self.identity(),'forward')
        self.publish(); self.publish(dict(action='claim',command_id=key))
        self.publish(dict(action='ack',command_id=key,succeeded=True,position=60))
        self.assertEqual(self.books.read('state',self.uid),before)
        after = self.listening.state(self.uid)['listening']
        for field in ('owner','epoch','revision','intent','seek_intent','play_id'):
            self.assertEqual(after[field],music[field])

    def test_long_poll_releases_account_lock_and_wakes_for_once_delivered_command(self):
        self.publish(); identity = self.identity()
        self.adapter.POLL_SECONDS = 2
        response = []
        thread = threading.Thread(target=lambda:response.append(self.publish()))
        thread.start()
        try:
            deadline = time.monotonic()+1
            while self.uid not in self.adapter.waiters and time.monotonic()<deadline: time.sleep(.01)
            self.assertIn(self.uid,self.adapter.waiters)
            with self.a.lock: key = self.adapter.enqueue(self.uid,identity,'pause')
            thread.join(1)
            self.assertFalse(thread.is_alive())
            self.assertEqual(response[0]['command']['id'],key)
        finally: thread.join(3)

    def remote_grant(self):
        self.publish()
        identity = self.identity()
        return self.grant, identity

    def proof(self, purpose):
        with self.a.lock:
            challenge = self.adapter.presence.challenge(self.uid,self.controller['session_id'],self.device,
                self.manifest['music_epoch'],purpose)
        return dict(nonce=challenge['nonce'],proof=hmac.new(bytes.fromhex('ab'*32),challenge['nonce'].encode(),hashlib.sha256).hexdigest())

    def test_remote_grant_routes_only_to_book_mailbox_and_requires_proof_per_receipt(self):
        grant, identity = self.remote_grant()
        remote = self.service.remote_media
        command = dict(action='control',command='seek',kind='audiobook',sessionID=identity['sessionID'],
            trackID=identity['trackID'],playID=str(self.manifest['revision']),epoch=str(identity['epoch']),position='40',**self.proof('seek'))
        result = remote.dispatch(grant, command)
        self.assertEqual(result['status'],'pending')
        with self.assertRaises(NativeError): remote.dispatch(grant,command)
        with self.assertRaises(NativeError):
            remote.dispatch(grant,dict(action='receipt',commandID=result['commandID'],nonce='bad',proof='bad'))
        self.publish()
        self.publish(dict(action='claim',command_id=result['commandID']))
        self.publish(dict(action='ack',command_id=result['commandID'],succeeded=True,position=40))
        result = remote.dispatch(grant,dict(action='receipt',commandID=result['commandID'],**self.proof('receipt')))
        self.assertEqual(result['status'],'succeeded')
        self.assertEqual(result['state']['kind'],'audiobook')
        self.assertEqual(result['state']['position'],40)

    def test_book_owner_cannot_be_controlled_through_stale_music_capabilities(self):
        grant, identity = self.remote_grant()
        remote = self.service.remote_media
        with self.assertRaises(NativeError):
            remote.create(self.uid,self.controller['access_token'],dict(id='wrong-music',owner_device_id=self.device,
                owner_epoch=identity['epoch'],**self.proof('status')))
        with self.assertRaises(NativeError):
            remote.dispatch(grant,dict(action='control',command='next',**self.proof('next')))
        self.clock[0] += 36
        self.assertTrue(self.adapter.owns_session(self.uid))
        self.assertIsNone(self.adapter.current(self.uid))
        with self.assertRaises(NativeError): remote.discovery(self.uid)

    def test_artwork_is_bounded_inline_jpeg_and_invalid_art_never_blocks_controls(self):
        # Minimal SOF fixture tests the transport envelope/dimension fence;
        # UIKit still owns decoding and falls back for invalid image content.
        def jpeg(width, height):
            return base64.b64encode(b'\xff\xd8\xff\xc0\x00\x08\x08'+height.to_bytes(2,'big')+width.to_bytes(2,'big')+b'\x01\xff\xd9').decode()
        small = jpeg(44,44)
        self.publish(dict(artwork=small))
        self.assertEqual(self.adapter.current(self.uid)['artwork'],small)
        for value in ('https://private.example/media?token=secret', 'a'*2001, jpeg(4096,4096),
                      base64.b64encode(b'\xff\xd8\xffbad\xff\xd9').decode()):
            self.publish(dict(artwork=value))
            self.assertIsNone(self.adapter.current(self.uid)['artwork'])
            self.assertEqual(self.adapter.current(self.uid)['kind'],'audiobook')

    def test_controller_revocation_before_delivery_cancels_pending_command(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid,identity,'seek',40)
        self.auth.revoke(self.uid,self.controller['session_id'])
        self.assertIsNone(self.publish()['command'])
        self.assertEqual(self.adapter.receipt(self.uid,key,identity)['status'],'failed')

    def test_controller_revocation_after_delivery_prevents_owner_claim(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid,identity,'resume')
        self.assertEqual(self.publish()['command']['id'],key)
        self.auth.revoke(self.uid,self.controller['session_id'])
        with self.assertRaises(BookError): self.publish(dict(action='claim',command_id=key))

    def test_command_claim_is_once_only_and_required_before_ack(self):
        self.publish(); identity = self.identity()
        key = self.adapter.enqueue(self.uid,identity,'pause')
        self.publish()
        with self.assertRaises(BookError): self.publish(dict(action='ack',command_id=key,succeeded=True))
        self.publish(dict(action='claim',command_id=key))
        with self.assertRaises(BookError): self.publish(dict(action='claim',command_id=key))


if __name__ == '__main__': unittest.main()
