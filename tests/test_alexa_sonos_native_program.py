"""Native program references remain account/household bound without controls."""
import hashlib
import sqlite3
import threading
from types import SimpleNamespace
import unittest
from urllib.parse import parse_qs, quote, unquote, urlsplit
from xml.etree import ElementTree as E

from app.alexa_sonos_native_program import capture, target, DIDL, DC, UPNP, RINCON
from app.sonos_service import SonosService


class NativeProgramTests(unittest.TestCase):
    def setUp(self):
        self.now, self.valid = 100, True
        self.db = sqlite3.connect(':memory:')
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''
          CREATE TABLE sonos_families(family TEXT PRIMARY KEY,household TEXT);
          CREATE TABLE sonos_media_links(digest TEXT,family TEXT,track INTEGER,role TEXT);
        ''')
        self.addCleanup(self.db.close)
        digest = lambda value: hashlib.sha256(value.encode()).hexdigest()
        account = SimpleNamespace(db=self.db, lock=threading.RLock(), digest=digest)
        auth = SimpleNamespace(origin='https://arrify.example', family_valid=lambda uid, family: self.valid and uid == 7 and family == 'native-family')
        self.service = SimpleNamespace(a=account, auth=auth, prefix='0123456789abcdef:')
        self.service.object_id = lambda kind, value: SonosService.object_id(self.service, kind, value)
        self.service.unpack = lambda value: SonosService.unpack(self.service, value)
        self.base, self.seed = 'Sonos_fixture-household', 'deadbeef'
        self.proof = digest('authenticated-artwork-fixture')
        self.db.execute('INSERT INTO sonos_families VALUES(?,?)', ('native-family', digest(self.base + '_' + self.seed)))
        self.db.execute('INSERT INTO sonos_media_links VALUES(?,?,?,?)', (self.proof, 'native-family', 21, 'artwork'))
        self.user = {'id': 7, 'family': 'native-family'}
        self.observer = SimpleNamespace(service=self.service,
            current=lambda position: (21, dict(self.user), self.proof, 'artwork'))
        self.program = {'id': self.service.object_id('channel', 'a' * 32), 'itemType': 'program',
            'title': 'Fixture & Radio', 'streamMetadata': {'logo': auth.origin + '/sonos-assets/channels/fixture.png?v=mark-v2'}}
        self.media = self.reference()

    def reference(self, sid=1872, serial=14):
        encoded = quote(self.program['id'], safe='')
        root = E.Element('{' + DIDL + '}DIDL-Lite')
        item = E.SubElement(root, '{' + DIDL + '}item', {'id': '100c206c' + encoded,
            'parentID': '0', 'restricted': 'true'})
        E.SubElement(item, '{' + DC + '}title').text = self.program['title']
        E.SubElement(item, '{' + UPNP + '}class').text = 'object.item.audioItem.audioBroadcast'
        number = str(sid * 256 + 7)
        E.SubElement(item, '{' + DIDL + '}desc', {'id': 'cdudn', 'nameSpace': RINCON}).text = (
            'SA_RINCON' + number + '_X_#Svc' + number + '-' + self.seed + '-Token')
        E.SubElement(item, '{' + UPNP + '}albumArtURI').text = self.program['streamMetadata']['logo']
        return {'CurrentURI': 'x-sonosapi-radio:' + encoded + '?sid=' + str(sid) + '&flags=0&sn=' + str(serial),
                'CurrentURIMetaData': E.tostring(root, encoding='unicode')}

    def bind(self, media=None, uid=7, household=None):
        return capture(self.observer, {}, media or self.media, household or self.base,
                       expected_user_id=uid, clock=lambda: self.now)

    def test_observed_account_values_and_selected_program_round_trip(self):
        binding = self.bind()
        selected = dict(self.program, id=self.service.object_id('channel', 'b' * 32))
        result = target(self.observer, binding, selected, self.base, user_id=7, clock=lambda: self.now)
        uri = urlsplit(result['CurrentURI'])
        self.assertEqual(unquote(uri.path), selected['id'])
        self.assertEqual(parse_qs(uri.query), {'sid': ['1872'], 'flags': ['0'], 'sn': ['14']})
        item = E.fromstring(result['CurrentURIMetaData'])[0]
        self.assertEqual(item.findtext('{' + DC + '}title'), selected['title'])
        self.assertEqual(item.findtext('{' + DIDL + '}desc'), binding.descriptor)
        self.assertTrue(unquote(item.get('id')).endswith(selected['id']))
        # The helper has no RPC/client dependency and cannot allocate a queue.
        self.assertFalse(hasattr(self.observer, 'send'))

    def test_another_observed_service_and_serial_are_not_defaulted(self):
        binding = self.bind(self.reference(sid=1111, serial=4))
        self.assertEqual((binding.service_id, binding.serial), (1111, 4))

    def test_wrong_user_household_seed_and_revocation_fail(self):
        with self.assertRaises(PermissionError):
            self.bind(uid=8)
        with self.assertRaises(PermissionError):
            self.bind(household='Sonos_another-household')
        self.db.execute('UPDATE sonos_families SET household=?', (self.service.a.digest(self.base),))
        with self.assertRaises(PermissionError):
            self.bind()
        self.valid = False
        with self.assertRaises(PermissionError):
            self.bind()

    def test_transport_namespace_and_query_tampering_fail(self):
        for old, new in (('sid=1872', 'sid=1872&sid=1'), ('sn=14', 'sn=4294967296'),
                         ('flags=0', 'flags=0&grant=unexpected'), ('x-sonosapi-radio:', 'https://foreign/'),
                         ('0123456789abcdef', 'fedcba9876543210')):
            with self.subTest(change=new), self.assertRaises((ValueError, LookupError)):
                self.bind(dict(self.media, CurrentURI=self.media['CurrentURI'].replace(old, new)))

    def test_account_descriptor_metadata_and_private_artwork_fail(self):
        for old, new in (('-deadbeef-', '-cafebabe-'), ('SA_RINCON479239', 'SA_RINCON479240'),
                         ('object.item.audioItem.audioBroadcast', 'object.container'),
                         ('id="100c206c', 'id="100c206dother'),
                         ('/sonos-assets/channels/fixture.png?v=mark-v2', '/api/v1/sonos/artwork/21?grant=unexpected')):
            with self.subTest(change=new), self.assertRaises((ValueError, PermissionError)):
                self.bind(dict(self.media, CurrentURIMetaData=self.media['CurrentURIMetaData'].replace(old, new)))
        with self.assertRaises(ValueError):
            self.bind(dict(self.media, CurrentURIMetaData='<!DOCTYPE private>' + self.media['CurrentURIMetaData']))

    def test_target_requires_fresh_same_user_same_household_and_live_media_proof(self):
        binding = self.bind()
        for uid, hh, now in ((8, self.base, 100), (7, 'Sonos_foreign', 100), (7, self.base, 120), (7, self.base, 99)):
            with self.subTest(uid=uid, now=now), self.assertRaises(PermissionError):
                target(self.observer, binding, self.program, hh, user_id=uid, clock=lambda: now)
        self.db.execute('DELETE FROM sonos_media_links')
        with self.assertRaises(PermissionError):
            target(self.observer, binding, self.program, self.base, user_id=7, clock=lambda: self.now)


if __name__ == '__main__':
    unittest.main()
