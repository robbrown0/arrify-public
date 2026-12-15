import http.client
import json
import unittest
import os
from unittest.mock import patch
from types import SimpleNamespace
from urllib.parse import urlsplit
import test_native_http as fixtures
from test_parties import Library


class SongShareHTTPTests(unittest.TestCase):
    setUp = fixtures.NativeHTTPTests.setUp
    tearDown = fixtures.NativeHTTPTests.tearDown

    def call(self, path, data=None, token=None):
        connection=http.client.HTTPConnection('127.0.0.1',self.server.server_port,timeout=5)
        headers={'Content-Type':'application/json'}
        if token:headers['Authorization']='Bearer '+token
        connection.request('POST' if data is not None else 'GET',path,
            None if data is None else json.dumps(data),headers)
        response=connection.getresponse();code=response.status;value=json.loads(response.read());connection.close()
        return code,value

    def prepare(self):
        self.server.library = Library()
        self.server.public_origin = 'https://music.example'
        _, pair = self.call('/api/v1/native/sessions', {'username':'listener','password':'long-test-password','device_name':'iPhone'})
        return pair['access_token']

    def raw(self, path):
        connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
        connection.request('GET', path)
        response = connection.getresponse()
        result = response.status, response.read(), dict(response.getheaders())
        connection.close()
        return result

    def share(self, token):
        code, value = self.call('/api/v1/native/song-shares', {'track_id':1}, token)
        self.assertEqual(code,200)
        parts = urlsplit(value['url']).path.split('/')
        return value, {'server_id':parts[2],'token':parts[3]}

    def test_native_share_and_other_account_resolution_never_grant_audio(self):
        token = self.prepare()
        share, link = self.share(token)
        self.assertEqual(len(link['token']),43)
        self.assertEqual(share['url'].split('/s/')[0],'https://music.example')
        self.assertNotIn(token,json.dumps(share))
        self.a.register('friend','long-friend-password','friend@example.invalid');self.a.approve('friend')
        _, friend = self.call('/api/v1/native/sessions', {'username':'friend','password':'long-friend-password','device_name':'iPad'})
        code, resolved = self.call('/api/v1/native/song-shares/resolve',link,friend['access_token'])
        self.assertEqual(code,200);self.assertEqual(resolved['track']['id'],1)
        self.assertEqual(self.call('/api/v1/native/song-shares/resolve',link)[0],401)
        self.assertEqual(self.call('/api/v1/native/song-shares',{'track_id':1})[0],401)
        self.assertEqual(self.raw('/api/v1/stream/1?share='+link['token'])[0],403)
        self.assertEqual(self.call('/api/v1/native/song-shares/resolve',{**link,'server_id':'f'*32},token)[0],409)

    def test_preview_composes_escaped_song_artist_brand_and_public_cover_only(self):
        token = self.prepare()
        self.server.library.tracks[1].update(title='A <song> "&"',artist='Artist <name>')
        self.server.artwork_calls=[]
        self.server.library.music=SimpleNamespace(bounded_artwork=lambda tid:('image/png',b'cover','confirmed'),artwork=lambda tid:None)
        self.server.library.supplemental_artwork=lambda *args,**kwargs:None
        share, link = self.share(token)
        path=urlsplit(share['url']).path
        code,body,headers=self.raw(path)
        self.assertEqual(code,200);self.assertIn(b'A &lt;song&gt; &quot;&amp;&quot;',body)
        self.assertIn(b'property="og:site_name" content="Arrify"',body)
        self.assertIn(b'property="og:image"',body);self.assertIn(b'arrify://song/',body)
        self.assertNotIn(b'/api/v1/stream',body);self.assertIn('noindex',headers['X-Robots-Tag'])
        self.assertEqual(self.raw(path+'/artwork')[:2],(200,b'cover'))
        self.assertEqual(self.raw(path+'extra')[0],404)
        self.assertEqual(self.raw('/s/'+link['server_id']+'/'+'z'*43)[0],404)

    def test_removed_replaced_song_and_deleted_sharer_invalidate_link(self):
        token = self.prepare();share,link=self.share(token)
        self.server.library.tracks[1]['title']='Another song'
        self.assertEqual(self.raw(urlsplit(share['url']).path)[0],404)
        self.assertEqual(self.call('/api/v1/native/song-shares/resolve',link,token)[0],404)
        self.server.library.tracks[1]['title']='Song 1';share,link=self.share(token)
        uid=self.a.identity(token,'native')['id']
        from app.account_deletion import erase
        with self.a.transaction():erase(self.a,uid)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM song_shares').fetchone()[0],0)
        self.assertEqual(self.raw(urlsplit(share['url']).path)[0],404)

    def test_share_validation_and_origin_cannot_leak_private_or_untrusted_addresses(self):
        token=self.prepare()
        for data in ({'track_id':True},{'track_id':0},{'track_id':1,'url':'https://attacker.invalid'},{'track_id':'1'}):
            self.assertEqual(self.call('/api/v1/native/song-shares',data,token)[0],400)
        self.assertEqual(self.call('/api/v1/native/song-shares',{'track_id':999},token)[0],404)
        for value in ('http://192.168.1.2','https://user:password@music.example','https://music.example/path','https://music.example#secret'):
            self.server.public_origin=value
            self.assertEqual(self.call('/api/v1/native/song-shares',{'track_id':1},token)[0],503)

    def test_association_keeps_party_links_and_includes_song_links_for_configured_app(self):
        with patch.dict(os.environ,{'ARRIFY_IOS_APP_IDS':'VW3VH2HPTV.com.robnets.arrify,invalid-app'}):
            code,body,_=self.raw('/.well-known/apple-app-site-association')
        self.assertEqual(code,200)
        details=json.loads(body)['applinks']['details']
        self.assertEqual(details[0]['appIDs'],['VW3VH2HPTV.com.robnets.arrify'])
        self.assertEqual(details[0]['components'],[{'/':'/party/join'},{'/':'/s/*'}])


if __name__ == '__main__':unittest.main()
