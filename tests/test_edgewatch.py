import io
import json
import tempfile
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
