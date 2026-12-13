import copy
import http.client
import json
import unittest
import uuid
from unittest.mock import patch
import test_native_media as media_fixtures


class DownloadedPlaybackTests(unittest.TestCase):
    setUp=media_fixtures.NativeMediaHTTPTests.setUp
    tearDown=media_fixtures.NativeMediaHTTPTests.tearDown
    cmd=media_fixtures.NativeMediaHTTPTests.cmd
    call=media_fixtures.NativeMediaHTTPTests.call
    raw=media_fixtures.NativeMediaHTTPTests.raw

    def request(self):
        state=self.s.listening.load(self.uid);d=state['listening']
        return {'operation_id':str(uuid.uuid4()),'queue_id':str(uuid.uuid4()),'occurrence_id':str(uuid.uuid4()),'device_id':'c'*32,'device_name':'Downloaded iPad',
                'expected':{'owner_device_id':d['owner'],'owner_epoch':d['epoch'],'queue_revision':d['revision'],
                            'current_track_id':state['current'],'intent':d['intent'],'play_id':d['play_id'],'playing':bool(d['playing'])},
                'ids':[3,2,1],'position_seconds':42,'duration_seconds':180,'playing':True,
                'output':'iPad Speaker','collection_id':'d'*64,'name':'Saved album'}

    def post(self,data):
        c=http.client.HTTPConnection('127.0.0.1',self.s.server_port,timeout=5)
        try:
            c.request('POST','/api/v1/native/music-downloads/playback',json.dumps(data),
                      {'Content-Type':'application/json','Authorization':'Bearer '+self.pair['access_token']})
            r=c.getresponse();return r.status,json.loads(r.read())
        finally:c.close()

    def test_explicit_download_claim_uses_authoritative_owner_and_receipt_once(self):
        request=self.request();before=self.s.listening.load(self.uid)['listening']
        status,result=self.post(request)
        self.assertEqual(status,200);self.assertEqual(result['owner_device_id'],'c'*32)
        self.assertGreater(result['owner_epoch'],before['epoch']);self.assertEqual(result['current_track_id'],3)
        self.assertEqual(result['position_seconds'],42);self.assertEqual(result['context']['kind'],'downloads')
        self.assertEqual(result['downloaded_playback_receipt']['id'],request['operation_id'])
        stored=self.s.listening.load(self.uid)
        public=self.p.public(stored)
        self.assertNotIn('_downloaded_playback_binding',public)
        self.assertNotIn('_downloaded_playback_receipt',public)
        self.assertNotIn('fingerprint',json.dumps(public))
        self.assertEqual(self.post(request)[0],200);self.assertEqual(self.s.listening.load(self.uid),stored)
        changed=copy.deepcopy(request);changed['position_seconds']=43
        self.assertEqual(self.post(changed)[0],409);self.assertEqual(self.s.listening.load(self.uid),stored)

    def test_newer_remote_intent_and_same_intent_pause_cannot_be_overridden(self):
        request=self.request();self.cmd('next')
        current=self.s.listening.load(self.uid)
        self.assertEqual(self.post(request)[0],409);self.assertEqual(self.s.listening.load(self.uid),current)
        request=self.request();d=self.s.listening.load(self.uid)['listening']
        self.s.listening.command(self.uid,{'action':'heartbeat','device_id':d['owner'],'owner_epoch':d['epoch'],
            'intent':d['intent'],'expected_current':request['expected']['current_track_id'],'position':0,'observed':'paused'})
        current=self.s.listening.load(self.uid)
        self.assertEqual(self.post(request)[0],409);self.assertEqual(self.s.listening.load(self.uid),current)

    def test_pause_seek_and_queue_changes_keep_occurrence_and_history_identity(self):
        request=self.request();status,first=self.post(request);self.assertEqual(status,200)
        history=self.a.db.execute('SELECT count(*) FROM history WHERE user_id=?',(self.uid,)).fetchone()[0]
        for playing,position,ids in ((False,50,[3,2,1]),(True,55,[3,1,2])):
            next_request=self.request()
            next_request.update(queue_id=request['queue_id'],occurrence_id=request['occurrence_id'],playing=playing,position_seconds=position,ids=ids)
            status,result=self.post(next_request);self.assertEqual(status,200)
            self.assertEqual(result['play_id'],first['play_id']);self.assertEqual(result['playing'],playing)
            self.assertEqual(result['position_seconds'],position);self.assertEqual(result['upcoming_track_ids'],ids[1:])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history WHERE user_id=?',(self.uid,)).fetchone()[0],history)

    def test_full_downloaded_queue_crosses_legacy_body_limit_without_truncation(self):
        request=self.request();request['ids']=[2**51+i for i in range(10000)]
        self.lib.tracks.update({i:{'id':i,'title':'Saved song','artist':'Fixture','album':'Fixture'} for i in request['ids']})
        self.assertGreater(len(json.dumps(request).encode()),128000)
        status,result=self.post(request)
        self.assertEqual(status,200)
        self.assertEqual(result['current_track_id'],request['ids'][0])
        self.assertEqual(result['upcoming_track_ids'],request['ids'][1:])
        self.assertEqual(self.s.listening.load(self.uid)['upcoming'],request['ids'][1:])
        too_many=self.request();too_many['ids']=request['ids']+[2**51+10000]
        self.assertEqual(self.post(too_many)[0],400)

    def test_remote_next_publishes_new_occurrence_without_duplicate_resume_history(self):
        request=self.request();status,first=self.post(request);self.assertEqual(status,200)
        d=first
        remote=self.s.listening.command(self.uid,{'action':'next','device_id':'a'*32,
            'expected_revision':d['queue_revision'],'expected_current':3,'expected_next':2,'transition_id':'remote-next'})
        status,body,_=self.raw('/api/v1/native/music-downloads/playback',Authorization='Bearer '+self.pair['access_token'])
        snapshot=json.loads(body);self.assertEqual(status,200)
        self.assertEqual(snapshot['queue_id'],request['queue_id'])
        self.assertNotEqual(snapshot['occurrence_id'],request['occurrence_id'])
        self.assertEqual(snapshot['playback']['current_track_id'],2)
        self.assertEqual(snapshot['playback']['upcoming_track_ids'],[1])
        updated=self.request();updated.update(queue_id=request['queue_id'],occurrence_id=snapshot['occurrence_id'],ids=[2,1],playing=False)
        status,paused=self.post(updated);self.assertEqual(status,200)
        self.assertEqual(paused['play_id'],remote['listening']['play_id'])

    def test_interruption_observation_preserves_intent_without_premature_history(self):
        request=self.request();request['observed']='interrupted'
        history=lambda:self.a.db.execute('SELECT count(*) FROM history WHERE user_id=?',(self.uid,)).fetchone()[0]
        before=history();status,result=self.post(request);self.assertEqual(status,200)
        self.assertTrue(result['playing']);self.assertEqual(result['observed'],'interrupted');self.assertEqual(history(),before)
        self.s.listening.command(self.uid,{'action':'heartbeat','device_id':'c'*32,'owner_epoch':result['owner_epoch'],
            'intent':result['intent'],'expected_current':3,'position':43,'duration':180,'observed':'playing'})
        self.assertEqual(history(),before+1)
        self.assertEqual(self.post(request)[0],200);self.assertEqual(history(),before+1)

    def test_state_changes_during_track_validation_roll_back_everything(self):
        request=self.request();original=self.lib.track;once=[False]
        def changed(tid):
            if not once[0]:
                once[0]=True
                self.s.listening.command(self.uid,{'action':'pause','device_id':'a'*32,'expected_revision':request['expected']['queue_revision']})
            return original(tid)
        with patch.object(self.lib,'track',side_effect=changed):self.assertEqual(self.post(request)[0],409)
        state=self.s.listening.load(self.uid)
        self.assertEqual(state['listening']['owner'],'a'*32);self.assertEqual(state['current'],1)
        self.assertNotIn('_downloaded_playback_receipt',state)

    def test_empty_owned_queue_can_be_claimed_without_a_fake_resume(self):
        # Queue Clear retains the current song. Build the distinct empty-owned
        # state left by an output claim before any music has been selected.
        state=self.s.listening.load(self.uid);state['current']=None;state['upcoming']=[]
        state['listening'].update(playing=False,observed='paused')
        self.p.save(self.uid,state)
        self.a.db.execute('DELETE FROM listening_status WHERE user_id=?',(self.uid,))
        request=self.request()
        self.assertIsNone(request['expected']['current_track_id'])
        status,result=self.post(request)
        self.assertEqual(status,200);self.assertEqual(result['current_track_id'],3)

    def test_invalid_missing_fences_and_public_json_cannot_activate_private_claim_flag(self):
        request=self.request()
        for change in ({'ids':[True]},{'ids':[1,1]},{'playing':1},{'position_seconds':float('inf')},
                       {'expected':{}},{'explicit_selection_owner':True}):
            self.assertEqual(self.post({**request,**change})[0],400)
        current=self.s.listening.load(self.uid)
        self.assertNotIn('_downloaded_playback_receipt',current)

    def test_revoked_session_during_preparation_cannot_commit(self):
        request=self.request();before=self.s.listening.load(self.uid);original=self.lib.track;once=[False]
        def revoke(tid):
            if not once[0]:
                once[0]=True;self.auth.revoke(self.uid,self.pair['session_id'])
            return original(tid)
        with patch.object(self.lib,'track',side_effect=revoke):self.assertEqual(self.post(request)[0],401)
        self.assertEqual(self.s.listening.load(self.uid),before)
