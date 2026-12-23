import http.client
import json
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs,urlparse
import test_native_media as media_fixtures
from app.native_music_downloads import NativeMusicDownloads
from app.native_auth import NativeError
from app.playlists import Playlists


class NativeMusicDownloadTests(unittest.TestCase):
    setUp=media_fixtures.NativeMediaHTTPTests.setUp
    tearDown=media_fixtures.NativeMediaHTTPTests.tearDown
    cmd=media_fixtures.NativeMediaHTTPTests.cmd
    call=media_fixtures.NativeMediaHTTPTests.call
    raw=media_fixtures.NativeMediaHTTPTests.raw

    def test_download_manifest_preserves_year_and_never_changes_the_audio_file(self):
        import hashlib
        before = (hashlib.sha256(self.audio.read_bytes()).hexdigest(), self.audio.stat().st_mtime_ns)
        original_title = self.lib.tracks[1]['title']
        self.lib.music._track_file = lambda tid: ({'mime_type': 'audio/mpeg', 'year': '2020',
                                                  'title': self.lib.tracks[tid]['title']}, str(self.audio))
        self.lib.tracks[1]['release_year'] = 1985
        status, result = self.manifest({'ids': [1, 2]})
        self.assertEqual(status, 200)
        self.assertEqual(result['items'][0]['track']['release_year'], 1985)
        self.assertNotIn('release_year', result['items'][1]['track'])
        self.assertEqual(result['items'][0]['track']['title'], original_title)
        self.assertEqual(self.lib.tracks[1]['title'], original_title)
        self.assertEqual(before, (hashlib.sha256(self.audio.read_bytes()).hexdigest(), self.audio.stat().st_mtime_ns))


    def manifest(self, data, token=None):
        c=http.client.HTTPConnection('127.0.0.1',self.s.server_port,timeout=5)
        try:
            c.request('POST','/api/v1/native/music-downloads/manifest',json.dumps(data),
                      {'Content-Type':'application/json','Authorization':'Bearer '+(token or self.pair['access_token'])})
            r=c.getresponse();return r.status,json.loads(r.read())
        finally:c.close()

    def test_download_survives_other_output_and_does_not_mutate_playback(self):
        before=self.s.listening.load(self.uid)
        status,manifest=self.manifest({'ids':[3,1]})
        self.assertEqual(status,200);self.assertEqual([x['track_id'] for x in manifest['items']],[3,1])
        self.assertEqual(self.s.listening.load(self.uid),before)
        url=manifest['items'][0]['url']
        self.cmd('takeover',device_id='b'*32)
        remote=self.s.listening.load(self.uid)
        self.assertEqual(self.raw(url)[:2],(200,self.audio.read_bytes()))
        self.assertEqual(self.s.listening.load(self.uid),remote)
        self.assertEqual(manifest['items'][0]['size_bytes'],self.audio.stat().st_size)

    def test_ranges_head_and_changed_representation_never_mix_bytes(self):
        status,manifest=self.manifest({'ids':[1]});self.assertEqual(status,200)
        url=manifest['items'][0]['url'];status,body,headers=self.raw(url)
        self.assertEqual(status,200);self.assertEqual(self.raw(url,'HEAD')[:2],(200,b''))
        status,part,partial=self.raw(url,Range='bytes=4-',**{'If-Range':headers['ETag']})
        self.assertEqual((status,part),(206,body[4:]));self.assertEqual(partial['ETag'],headers['ETag'])
        self.audio.write_bytes(b'changed-audio-bytes!')
        self.assertEqual(self.raw(url,Range='bytes=4-',**{'If-Range':headers['ETag']})[0],403)

    def test_download_grant_is_not_an_api_or_playback_capability(self):
        _,manifest=self.manifest({'ids':[1]});url=manifest['items'][0]['url'];token=parse_qs(urlparse(url).query)['download_grant'][0]
        self.assertEqual(self.raw(url.replace('/audio/1?','/audio/2?'))[0],403)
        self.assertEqual(self.raw(url+'&download_grant=duplicate')[0],403)
        self.assertEqual(self.raw(url+'&profile=original')[0],403)
        self.assertEqual(self.raw('/api/v1/me',Authorization='Bearer '+token)[0],403)
        self.assertEqual(self.raw('/api/v1/stream/1?download_grant='+token)[0],403)
        self.assertEqual(self.raw(url[:-1]+('A' if url[-1]!='A' else 'B'))[0],403)
        self.assertEqual(self.raw('/api/v1/native/music-downloads/audio/1')[0],403)

    def test_revoke_family_frozen_account_and_expiry_block_new_transfers(self):
        _,manifest=self.manifest({'ids':[1]});url=manifest['items'][0]['url']
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?',(self.uid,));self.assertEqual(self.raw(url)[0],403)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?',(self.uid,))
        download=NativeMusicDownloads(self.s,now=lambda:manifest['items'][0]['url_expires'])
        with self.assertRaises(NativeError):download.identity(1,parse_qs(urlparse(url).query))
        self.auth.revoke(self.uid,self.pair['session_id'])
        self.assertEqual(self.raw(url)[0],403)

    def test_playlist_snapshot_refuses_mixed_pages_and_checks_read_access(self):
        pid=Playlists(self.a,self.lib).edit(self.uid,{'name':'Private download','track_ids':[1,2,3]})['id']
        source={'kind':'playlists','id':str(pid)}
        _,manifest=self.manifest({'source':source})
        self.assertEqual(manifest['total'],3)
        Playlists(self.a,self.lib).edit(self.uid,{'id':pid,'track_ids':[3,2,1]})
        self.assertEqual(self.manifest({'source':source,'offset':1,'revision':manifest['revision']})[0],409)
        with patch('app.native_music_downloads.selection',side_effect=NativeError(404,'not_found','Playlist not found.')):
            self.assertEqual(self.manifest({'source':source})[0],404)

    def test_invalid_requests_and_authentication_revoked_during_preparation(self):
        for data in ({'ids':[True]},{'ids':list(range(1,26))},{'ids':[]},{'ids':[1],'offset':1},
                     {'source':{'kind':'channels','id':'station'}},{'ids':[1],'owner_epoch':1}):
            self.assertEqual(self.manifest(data)[0],400)
        original=self.s.native_media.duration
        def revoke(*args):
            self.auth.revoke(self.uid,self.pair['session_id']);return original(*args)
        with patch.object(self.s.native_media,'duration',side_effect=revoke):
            self.assertEqual(self.manifest({'ids':[1]})[0],401)
