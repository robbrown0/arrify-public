import io
import json
import tempfile
import sqlite3
from app.playback_network import PlaybackNetwork, observe_music
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
from app.accounts import Accounts
from app.library import Player
from app.listening import Listening
from app.edgewatch import snapshot, dispatch, PREFIX
from app.server import Handler, Error


class EdgewatchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.a = Accounts(self.tmp.name); self.now = 200000
        for uid in (1, 2):
            self.a.db.execute('INSERT INTO users(id,username,password,approved,created) VALUES(?,?,?,1,1)', (uid, 'user'+str(uid), '!fixture'))
            self.a.db.execute('INSERT INTO sessions VALUES(?,?,?,?)', ('secret'+str(uid), uid, self.now+100, 'web'))
        self.lib = SimpleNamespace(index_lock=threading.RLock(), tracks={10: {'id':10, 'title':'Song', 'artist':'Artist', 'album':'Album', 'path':'/private/media'}})
        self.d = dict(owner='a'*32, epoch=2, intent=4, ack=4, seen=self.now-5, observed='playing', playing=True, device_name='iPhone', output='AirPlay', duration=300, play_id=7, quality='Lossless', profile='original')
        self.s = dict(current=10, upcoming=[11], position=12, listening=self.d)
        self.save()
        self.server = SimpleNamespace(accounts=self.a, library=self.lib, listening=Listening(Player(self.a, self.lib)), audiobooks=None, player=Player(self.a, self.lib))
        self.secret = Path(self.tmp.name)/'secrets/edgewatch-token'; self.secret.parent.mkdir(); self.secret.write_text('t'*48)
    def tearDown(self):
        self.a.db.close(); self.tmp.cleanup()
    def save(self):
        self.a.db.execute('INSERT OR REPLACE INTO player VALUES(1,?)', (json.dumps(self.s),))
    def snap(self): return snapshot(self.server, self.now)
    def handler(self, path=None, token=None):
        h = Handler.__new__(Handler); h.path = path or PREFIX+'/now-playing'; h.command='GET'
        h.headers = {'Authorization': 'Bearer '+('t'*48 if token is None else token)}; h.server=self.server
        h.json=Mock(); h.send=Mock(); h.artwork=Mock(); return h
    def book(self, age=2, valid=True):
        state = dict(book_id='book-id', title='Book', book={'author':'Writer','duration':1000,'parts':[{'path':'/private/book'}]}, device_id='a'*32, revision=2, lease='secret-lease', anchor='secret1', position=20, playing=True, reported_at=self.now-age)
        self.server.audiobooks = SimpleNamespace(read=lambda *args:state, valid=lambda *args:valid)
        return state
    def test_music_dto_and_read_only_snapshot(self):
        before=self.a.db.total_changes; row=self.snap()['sessions'][0]
        self.assertEqual(row['user']['username'],'user1'); self.assertTrue(row['playing'])
        self.assertEqual(row['cover_url'],PREFIX+'/artwork/1/music/10'); self.assertEqual(row['position_seconds'],12)
        encoded=json.dumps(row)
        for private in ('secret1','/private','upcoming','a'*32): self.assertNotIn(private,encoded)
        self.assertEqual(self.a.db.total_changes,before)
    def test_heartbeat_fencing_pending_pause_and_expiry(self):
        status={**self.d,'current':10,'position':80,'seen':self.now-1,'observed':'paused'}
        self.a.db.execute('INSERT INTO listening_status VALUES(1,?)',(json.dumps(status),))
        row=self.snap()['sessions'][0]; self.assertEqual(row['state'],'paused'); self.assertEqual(row['position_seconds'],80)
        status['owner']='b'*32
        self.a.db.execute('UPDATE listening_status SET status=?',(json.dumps(status),))
        self.assertEqual(self.snap()['sessions'][0]['position_seconds'],12)
        self.d['ack']=3; self.save(); self.assertEqual(self.snap()['sessions'][0]['state'],'buffering')
        self.d['seen']=self.now-20; self.save(); self.assertEqual(self.snap()['sessions'],[])
        self.d['seen']=self.now+1; self.save(); self.assertEqual(self.snap()['sessions'],[])
    def test_accounts_frozen_deleted_expired_or_unapproved_are_excluded(self):
        for field in ('frozen','deleted_at'):
            self.a.db.execute('UPDATE users SET '+field+'=1 WHERE id=1'); self.assertEqual(self.snap()['sessions'],[])
            self.a.db.execute('UPDATE users SET '+field+'=0 WHERE id=1')
        self.a.db.execute('UPDATE users SET approved=0 WHERE id=1'); self.assertEqual(self.snap()['sessions'],[])
        self.a.db.execute('UPDATE users SET approved=1 WHERE id=1')
        self.a.db.execute('UPDATE sessions SET expires=?',(self.now,)); self.assertEqual(self.snap()['sessions'],[])
    def test_book_takes_precedence_and_stale_book_does_not_revive_parked_music(self):
        book=self.book(); row=self.snap()['sessions'][0]
        self.assertEqual(row['media_type'],'audiobook'); self.assertEqual(row['creator'],'Writer')
        self.assertNotIn('secret-lease',json.dumps(row)); self.assertNotIn('/private',json.dumps(row))
        book['reported_at']=self.now-60; self.assertEqual(self.snap()['sessions'],[])
        self.book(valid=False); self.assertEqual(self.snap()['sessions'][0]['media_type'],'music')
    def test_external_providers_and_untrusted_cover(self):
        self.a.db.execute('CREATE TABLE spotify_party_playback(user_id INTEGER,payload TEXT)')
        self.a.db.execute('CREATE TABLE party_entries(id INTEGER,party_id TEXT,metadata TEXT)')
        self.a.db.execute('INSERT INTO party_entries VALUES(3,?,?)',('party',json.dumps({'id':'sp-id','title':'Spotify Song','artist':'Singer','artwork':'https://i.scdn.co/image/image-id'})))
        self.a.db.execute('INSERT INTO spotify_party_playback VALUES(1,?)',(json.dumps(dict(party_id='party',device_id='owner',seen=self.now-1,entry_id=3,epoch=1,observed='playing')),))
        row=self.snap()['sessions'][0]; self.assertEqual(row['source'],'spotify'); self.assertFalse(row['cover_requires_auth'])
        self.a.db.execute('UPDATE party_entries SET metadata=?',(json.dumps({'artwork':'https://attacker.example/image'}),))
        self.assertIsNone(self.snap()['sessions'][0]['cover_url'])
    def test_route_auth_missing_wrong_rotated_and_unrelated(self):
        h=self.handler(token='bad')
        with self.assertRaises(Error) as e:dispatch(h,h.path)
        self.assertEqual(e.exception.status,401)
        h=self.handler()
        with patch('app.edgewatch.time.time',return_value=self.now): self.assertTrue(dispatch(h,h.path))
        self.assertEqual(h.json.call_args.args[0]['schema_version'],1)
        self.secret.write_text('r'*48)
        with self.assertRaises(Error) as e:dispatch(h,h.path)
        self.assertEqual(e.exception.status,401)
        self.secret.unlink()
        with self.assertRaises(Error) as e:dispatch(h,h.path)
        self.assertEqual(e.exception.status,503)
        self.assertFalse(dispatch(h,'/api/v1/admin/users'))
        with self.assertRaises(PermissionError): self.a.identity('t'*48,'native')
    def test_cover_only_current_music_and_book(self):
        h=self.handler(PREFIX+'/artwork/1/music/10')
        with patch('app.edgewatch.time.time',return_value=self.now):dispatch(h,h.path)
        h.artwork.assert_called_once_with(10,{'grant':['integration']})
        with patch('app.edgewatch.time.time',return_value=self.now+30):
            with self.assertRaises(Error) as e:dispatch(h,h.path)
        self.assertEqual(e.exception.status,404)
        self.book(); response=io.BytesIO(b'image');response.headers={'Content-Type':'image/jpeg'}
        self.server.audiobooks.provider=SimpleNamespace(user=Mock(return_value=response))
        h=self.handler(PREFIX+'/artwork/1/audiobook/book-id')
        with patch('app.edgewatch.time.time',return_value=self.now):dispatch(h,h.path)
        self.assertEqual(h.send.call_args.args[:3],(200,b'image','image/jpeg'))
    def test_get_route_uses_only_integration_auth(self):
        h=self.handler();h.identity=Mock(side_effect=AssertionError('must not use account auth'))
        with patch('app.edgewatch.time.time',return_value=self.now):h.get()
        self.assertEqual(h.json.call_args.args[0]['summary']['playing'],1)

    def test_rate_limit_returns_429(self):
        h=self.handler()
        with patch.object(self.a,'rate_limit',side_effect=ValueError('rate limited')):
            with self.assertRaises(Error) as e:dispatch(h,h.path)
        self.assertEqual(e.exception.status,429)
    def test_two_users_can_have_independent_sessions(self):
        self.a.db.execute('INSERT INTO player VALUES(2,?)',(json.dumps(self.s),))
        rows=self.snap()['sessions']
        self.assertEqual([x['user']['id'] for x in rows],[1,2])
        self.assertNotEqual(rows[0]['session_id'],rows[1]['session_id'])

    def test_network_fields_original_bitrate_and_revision_fencing(self):
        catalog = sqlite3.connect(':memory:')
        self.addCleanup(catalog.close)
        catalog.executescript("""CREATE TABLE tracks(id INTEGER,modified_ns INTEGER,available INTEGER,size INTEGER,mime_type TEXT);
            CREATE TABLE track_technical(track_id INTEGER,file_modified_ns INTEGER,bitrate_kbps INTEGER,codec TEXT);
            INSERT INTO tracks VALUES(10,99,1,36000000,'audio/flac');
            INSERT INTO track_technical VALUES(10,99,932,'audio/flac');""")
        self.lib.music=SimpleNamespace(lock=threading.RLock(),db=catalog)
        tick=[100.0]; network=PlaybackNetwork(clock=lambda:tick[0]);self.server.playback_network=network
        h=self.handler();h.client_address=('203.0.113.25',1234)
        network.observe(1,'library',self.d['owner'],self.d['epoch'],h)
        tick[0]=110.1;network.sent(1,500000);tick[0]=111
        row=self.snap()['sessions'][0]
        self.assertEqual((row['client_ip'],row['bitrate_kbps'],row['bitrate_source']),('203.0.113.25',932,'source_metadata'))
        self.assertEqual((row['bandwidth_bytes'],row['bandwidth_bps'],row['bandwidth_window_seconds']),(500000,400000,10))
        self.assertEqual((row['encoding'],row['encoding_source']),('FLAC','source_metadata'))
        catalog.execute('UPDATE tracks SET modified_ns=100')
        self.assertEqual(self.snap()['sessions'][0]['bitrate_kbps'],960)
        self.assertEqual(self.snap()['sessions'][0]['bitrate_source'],'file_average')
        for profile,rate in (('aac',192),('mp3',192),('pcm',1411.2),('flac',None),('',None)):
            self.d['profile']=profile;self.save()
            self.assertEqual(self.snap()['sessions'][0]['bitrate_kbps'],rate)
            self.assertEqual(self.snap()['sessions'][0]['encoding'],profile.upper() if profile else None)
        self.d['profile']='aac';self.d['ack']=3;self.save()
        self.assertIsNone(self.snap()['sessions'][0]['bitrate_kbps'])
        self.d['epoch']+=1;self.save()
        self.assertIsNone(self.snap()['sessions'][0]['client_ip'])

    def test_unknown_rates_are_null_and_book_average_uses_current_part(self):
        row=self.snap()['sessions'][0]
        for key in ('client_ip','bitrate_kbps','bandwidth_bps'):self.assertIsNone(row[key])
        book=self.book()
        book['book']['parts']=[dict(start=0,duration=10,size_bytes=10000),dict(start=10,duration=30,size_bytes=480000)]
        row=self.snap()['sessions'][0]
        self.assertEqual((row['bitrate_kbps'],row['bitrate_source']),(128,'file_average'))
        book['book']['parts'][1]['size_bytes']=0
        self.assertIsNone(self.snap()['sessions'][0]['bitrate_kbps'])

    def test_observe_only_matching_playback_device_heartbeat(self):
        self.server.playback_network=PlaybackNetwork()
        h=self.handler();h.client_address=('203.0.113.25',1234)
        data=dict(action='heartbeat',device_id=self.d['owner'],owner_epoch=2,intent=4,expected_current=10)
        for changed in (dict(action='pause'),dict(device_id='b'*32),dict(owner_epoch=1),dict(expected_current=11),dict(intent=3)):
            observe_music(h,1,{**data,**changed})
            self.assertIsNone(self.snap()['sessions'][0]['client_ip'])
        observe_music(h,1,data)
        self.assertEqual(self.snap()['sessions'][0]['client_ip'],'203.0.113.25')

    def test_encoding_never_guesses_aac_from_mp4_container(self):
        from app.edgewatch import encoding
        self.assertEqual(encoding('audio/mp4; codecs="mp4a.40.2"'),'AAC')
        self.assertEqual(encoding('audio/mp4; codecs="alac"'),'ALAC')
        self.assertIsNone(encoding('audio/mp4'))
        self.assertIsNone(encoding('audio/wav'))
