import hashlib
import http.client
import json
import os
from pathlib import Path
import struct
import tempfile
import threading
from types import SimpleNamespace
import unittest
import zlib
from app import carplay_artwork
from app.native_auth import NativeSessions
from app.native_library import overview
import test_party_http as fixtures


def png(color=b'\x10\x80\xff'):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b'\x00' + color)) + chunk(b'IEND', b''))


class CarPlayArtworkFilesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.accounts = SimpleNamespace(directory=Path(self.tmp.name))
        self.directory = self.accounts.directory / 'carplay-artwork'
        self.directory.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_content_revision_changes_and_other_instance_cannot_see_file(self):
        path = self.directory / 'custom-station.png'
        path.write_bytes(png())
        first = carplay_artwork.image(self.accounts, 'custom-station')
        self.assertEqual(first[:2], ('image/png', png()))
        self.assertEqual(first[2], hashlib.sha256(png()).hexdigest()[:24])
        with tempfile.TemporaryDirectory() as other:
            self.assertIsNone(carplay_artwork.url(SimpleNamespace(directory=Path(other)), 'custom-station'))
        previous = carplay_artwork.url(self.accounts, 'custom-station')
        path.write_bytes(png(b'\xff\x10\x80'))
        self.assertNotEqual(carplay_artwork.url(self.accounts, 'custom-station'), previous)

    def test_missing_invalid_oversized_and_unsafe_paths_fail_closed(self):
        self.assertIsNone(carplay_artwork.image(self.accounts, 'missing'))
        path = self.directory / 'custom-station.png'
        for content in (b'', b'<svg/>', b'not an image', png() + b'0' * carplay_artwork.MAX_BYTES):
            path.write_bytes(content)
            self.assertIsNone(carplay_artwork.image(self.accounts, 'custom-station'))
        path.write_bytes(png())
        for slug in ('../custom-station', '../outside', 'CUSTOM', 'a/b', 'a\\b', '.', '', 'a'*101, None):
            self.assertIsNone(carplay_artwork.image(self.accounts, slug))
        (self.directory / 'wrong.jpg').write_bytes(png())
        self.assertIsNone(carplay_artwork.image(self.accounts, 'wrong'))

    def test_symlink_files_directories_and_special_files_are_not_read(self):
        outside = self.accounts.directory / 'outside.png'; outside.write_bytes(png())
        (self.directory / 'linked.png').symlink_to(outside)
        self.assertIsNone(carplay_artwork.image(self.accounts, 'linked'))
        os.mkfifo(self.directory / 'fifo.png')
        self.assertIsNone(carplay_artwork.image(self.accounts, 'fifo'))
        real = self.accounts.directory / 'real-tiles'
        self.directory.rename(real)
        self.directory.symlink_to(real, target_is_directory=True)
        self.assertIsNone(carplay_artwork.image(self.accounts, 'linked'))


class CarPlayArtworkHTTPTests(unittest.TestCase):
    setUpBase = fixtures.PartyHTTPTests.setUp
    tearDown = fixtures.PartyHTTPTests.tearDown
    call = fixtures.PartyHTTPTests.call

    def setUp(self):
        self.setUpBase()
        self.directory = self.a.directory / 'carplay-artwork'; self.directory.mkdir()
        self.tile = self.directory / 'custom-station.png'; self.tile.write_bytes(png())
        self.rows = [{'slug':'custom-station','name':'My station','section':'channels','tracks':2,
                      'artwork':'/existing/art.png'},
                     {'slug':'other-station','name':'Other station','section':'channels','tracks':1},
                     {'slug':'my-playlist','name':'Playlist','section':'playlists','tracks':2}]
        self.lib.collections = lambda: self.rows
        self.lib.index_lock = threading.RLock()
        self.lib.albums = {}; self.lib.artists = {}; self.lib.suggestions = lambda: []
        self.preferences([{'slug':'custom-station','name':'My station','hidden':False}])
        self.token = NativeSessions(self.a).login({'username':'partyhost','password':'a-strong-password',
                                                  'device_name':'CarPlay test'})['access_token']

    def preferences(self, items, uid=1):
        with self.a.lock, self.a.db:
            self.a.db.execute('INSERT OR REPLACE INTO station_preferences(user_id,items,revision) VALUES(?,?,1)',
                              (uid, json.dumps(items)))

    def raw(self, path, token=None):
        connection = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        connection.request('GET', path, headers={'Authorization':'Bearer '+token} if token else {})
        response = connection.getresponse()
        result = response.status, response.read(), dict(response.getheaders())
        connection.close(); return result

    def test_native_metadata_and_cookie_or_native_access_keep_existing_art_unchanged(self):
        status, body, _ = self.raw('/api/v1/native/library', self.token)
        self.assertEqual(status, 200)
        items = json.loads(body)['items']
        station = next(x for x in items if x['id']=='custom-station')
        self.assertEqual(station['artwork'], '/existing/art.png')
        url = station['carplay_artwork']
        self.assertTrue(url.startswith(carplay_artwork.PREFIX+'custom-station?v='))
        self.assertFalse(any('carplay_artwork' in x for x in items if x['kind']!='channels'))
        status, body, headers = self.raw(url, self.token)
        self.assertEqual((status, body), (200, png()))
        self.assertEqual(headers['Content-Type'], 'image/png')
        self.assertEqual(headers['Cache-Control'], 'private, max-age=86400')
        self.assertEqual(headers['Vary'], 'Cookie, Authorization')
        self.assertEqual(self.call(url, cookie=self.hostcookie)[0], 200)
        self.assertEqual(self.raw(url)[0], 403)
        self.tile.write_bytes(png(b'\xff\x10\x80'))
        self.assertEqual(self.raw(url, self.token)[0], 404, 'Old revisions cannot cache different bytes')
        new = overview(self.lib, self.a, 1)['items'][0]['carplay_artwork']
        self.assertNotEqual(url, new)
        self.assertEqual(self.raw(new, self.token)[0], 200)

    def test_hidden_missing_unavailable_and_other_users_channels_are_denied(self):
        url = carplay_artwork.url(self.a, 'custom-station')
        self.a.register('otheruser','another-strong-password',email='other@example.invalid')
        self.a.approve('otheruser')
        other = self.a.db.execute("SELECT id FROM users WHERE username='otheruser'").fetchone()[0]
        self.preferences([], uid=other)
        other_token = NativeSessions(self.a).login({'username':'otheruser','password':'another-strong-password',
                                                   'device_name':'Other account'})['access_token']
        self.assertEqual(self.raw(url, other_token)[0], 404)
        self.assertFalse(any(x['kind']=='channels' for x in overview(self.lib, self.a, other)['items']))
        self.preferences([{'slug':'custom-station','name':'My station','hidden':True}])
        self.assertEqual(self.raw(url, self.token)[0], 404)
        self.assertNotIn('custom-station', [x['id'] for x in overview(self.lib, self.a, 1)['items']])
        self.preferences([{'slug':'custom-station','name':'My station','hidden':False}])
        self.rows = [x for x in self.rows if x['slug']!='custom-station']
        self.assertEqual(self.raw(url, self.token)[0], 404)
        placeholder = next(x for x in overview(self.lib, self.a, 1)['items'] if x['id']=='custom-station')
        self.assertNotIn('carplay_artwork', placeholder)
        self.rows.append({'slug':'custom-station','name':'My station','section':'channels','tracks':1})
        self.preferences([], uid=1)
        self.assertEqual(self.raw(url, self.token)[0], 404)
        self.preferences([{'slug':'custom-station','name':'My station','hidden':False}])
        self.tile.unlink()
        self.assertEqual(self.raw(url, self.token)[0], 404)
        self.assertNotIn('carplay_artwork', overview(self.lib, self.a, 1)['items'][0])

    def test_route_rejects_traversal_duplicate_revision_and_writes(self):
        for slug in ('..%2Foutside', 'custom-station/extra', '%2Fetc%2Fpasswd'):
            self.assertEqual(self.raw(carplay_artwork.PREFIX+slug, self.token)[0], 404)
        url = carplay_artwork.url(self.a, 'custom-station')
        self.assertEqual(self.raw(url+'&v=other', self.token)[0], 404)
        self.assertEqual(self.call(url, {}, self.hostcookie, self.a.csrf(self.session))[0], 404)
