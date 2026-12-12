import json
from types import SimpleNamespace
from unittest.mock import patch
import unittest
from urllib.parse import urlencode
from app.media_identity import source_revision
import test_native_media as media_fixtures


class NativeSoundTests(unittest.TestCase):
    setUp=media_fixtures.NativeMediaHTTPTests.setUp
    tearDown=media_fixtures.NativeMediaHTTPTests.tearDown
    cmd=media_fixtures.NativeMediaHTTPTests.cmd
    call=media_fixtures.NativeMediaHTTPTests.call
    raw=media_fixtures.NativeMediaHTTPTests.raw

    def level(self,**changes):
        query={'track_id':1,'source_revision':source_revision(str(self.audio)),'mode':'track',**changes}
        status,body,_=self.raw('/api/v1/native/sound/leveling?'+urlencode(query),Authorization='Bearer '+self.pair['access_token'])
        return status,json.loads(body)

    def test_source_bound_analysis_is_metadata_only_and_preserves_playback(self):
        before=self.s.listening.load(self.uid);audio=self.audio.read_bytes()
        self.s.sound.status=lambda tid,mode:{'status':'ready','gain_db':-4,'mode':mode}
        status,result=self.level();self.assertEqual(status,200)
        self.assertEqual(result['gain_db'],-4);self.assertEqual(result['source_revision'],source_revision(str(self.audio)))
        self.assertEqual(self.audio.read_bytes(),audio);self.assertEqual(self.s.listening.load(self.uid),before)
        self.assertEqual(self.level(source_revision='a'*64)[0],409)
        for change in ({'mode':'unknown'},{'source_revision':'bad'},{'track_id':True}):self.assertEqual(self.level(**change)[0],400)

    def test_file_changes_or_account_revocation_during_analysis_cannot_return_gain(self):
        def changed(tid,mode):
            self.audio.write_bytes(b'new-file')
            return {'status':'ready','gain_db':3,'mode':mode}
        self.s.sound.status=changed
        self.assertEqual(self.level()[0],409)
        def revoked(tid,mode):
            self.auth.revoke(self.uid,self.pair['session_id'])
            return {'status':'ready','gain_db':3,'mode':mode}
        self.s.sound.status=revoked
        self.assertEqual(self.level()[0],401)

    def test_native_preferences_use_existing_account_scoped_sound_settings(self):
        from app.sound import Sound
        sound=Sound(self.tmp.name,self.lib,self.a);self.s.sound=sound
        status,body,_=self.raw('/api/v1/native/sound',Authorization='Bearer '+self.pair['access_token'])
        self.assertEqual(status,200);self.assertEqual(json.loads(body)['leveling'],'off')
        sound.preferences(self.uid,{'leveling':'album','gapless':True})
        status,body,_=self.raw('/api/v1/native/sound',Authorization='Bearer '+self.pair['access_token'])
        self.assertEqual(status,200);self.assertEqual(json.loads(body)['leveling'],'album')
        self.assertEqual(sound.preferences(self.uid+1)['leveling'],'off')
        sound.db.close()

    def test_source_outage_is_a_metadata_conflict_without_changing_playback(self):
        before=self.s.listening.load(self.uid)
        with patch.object(self.lib.music,'_track_file',side_effect=OSError('unavailable')):
            self.assertEqual(self.level()[0],409)
        self.assertEqual(self.s.listening.load(self.uid),before)
