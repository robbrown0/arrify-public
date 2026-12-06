"""Real WAL connections must remain writable while inventory does file I/O."""
import json
import fcntl
import importlib.util
from pathlib import Path
import sqlite3
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from hitdiscovery.catalog import seed
from hitdiscovery.inventory import scan_files
from hitdiscovery.store import Store


class InventoryWriteContentionTests(unittest.TestCase):
    def source_catalog(self, directory, music):
        path = directory / 'catalog.db'
        with sqlite3.connect(path) as db:
            db.executescript('''
                CREATE TABLE tracks(id,source,relative_path,size,modified_ns,available);
                CREATE TABLE track_metadata(track_id,file_modified_ns,title,artist,album,year,confidence);
            ''')
            for i, name in enumerate(('one.flac', 'two.flac'), 1):
                db.execute('INSERT INTO tracks VALUES(?,?,?,?,?,?)', (i, 'nas', name, 10, 20, 1))
                db.execute('INSERT INTO track_metadata VALUES(?,?,?,?,?,?,?)', (i, 20, name, 'Artist', 'Album', '2000', 1))
        return path

    def stores(self, directory):
        writer = Store(directory / 'discovery.sqlite3')
        metadata = Store(directory / 'discovery.sqlite3')
        metadata.db.execute('PRAGMA busy_timeout=0')
        self.addCleanup(writer.db.close)
        self.addCleanup(metadata.db.close)
        return writer, metadata

    def test_catalog_path_resolution_does_not_hold_writer_lock(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            source = self.source_catalog(directory, music)
            writer, metadata = self.stores(directory)
            resolve = Path.resolve
            probes = []

            def resolving(path, *args, **kwargs):
                if path == music / 'two.flac':
                    # Another request arrives while the scanner resolves a NAS
                    # path, after preparing its first file. Use a real SQLite
                    # connection with no busy wait so a held lock fails clearly.
                    metadata.cache('during-path-resolution', {'ok': True})
                    probes.append(True)
                return resolve(path, *args, **kwargs)

            with patch.object(Path, 'resolve', resolving):
                self.assertEqual(seed(writer, source, {'nas': str(music)}), 2)
            self.assertEqual(probes, [True])
            self.assertEqual(metadata.cached('during-path-resolution'), {'ok': True})
            self.assertEqual(writer.db.execute('SELECT COUNT(*) FROM files').fetchone()[0], 2)

    def test_existing_seed_entries_avoid_noop_writes_and_nas_file_resolution(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            source = self.source_catalog(directory, music)
            writer, metadata = self.stores(directory)
            self.assertEqual(seed(writer, source, {'nas': str(music)}), 2)
            statements = []
            writer.db.set_trace_callback(statements.append)
            resolve = Path.resolve

            def resolving(path, *args, **kwargs):
                if path.suffix == '.flac':
                    self.fail('A cached seed path should be validated by the ordinary file scan')
                return resolve(path, *args, **kwargs)

            with patch.object(Path, 'resolve', resolving):
                self.assertEqual(seed(writer, source, {'nas': str(music)}), 0)
            self.assertFalse(any(s.lstrip().upper().startswith(('INSERT', 'UPDATE', 'DELETE', 'BEGIN')) for s in statements))
            metadata.cache('after-unchanged-seed', {})

    def test_new_symlink_escape_is_not_seeded(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            outside = directory / 'outside.flac'
            outside.write_bytes(b'fixture')
            (music / 'one.flac').symlink_to(outside)
            source = self.source_catalog(directory, music)
            writer, metadata = self.stores(directory)
            self.assertEqual(seed(writer, source, {'nas': str(music)}), 1)
            paths = [r[0] for r in writer.db.execute('SELECT path FROM files')]
            self.assertEqual(paths, [str(music / 'two.flac')])

    def test_tag_reads_do_not_hold_writer_lock(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            files = [f'{i:03d}.mp3' for i in range(256)]
            for item in files:
                (music / item).write_bytes(b'fixture')
            writer, metadata = self.stores(directory)
            probes = []

            def reading(path, **kwargs):
                if Path(path).name in ('001.mp3', '251.mp3'):
                    metadata.cache('during-tag-read', {'ok': True})
                    probes.append(True)
                return SimpleNamespace(tags={'artist': ['Artist'], 'title': [Path(path).stem], 'album': ['Album']})

            with patch.dict(sys.modules, {'mutagen': SimpleNamespace(File=reading)}), patch('hitdiscovery.inventory.os.walk', return_value=[(str(music), [], files)]):
                tracks, summary = scan_files(writer, [str(music)])
            self.assertEqual(probes, [True, True])
            self.assertEqual(len(tracks), 256)
            self.assertEqual(summary['missing_or_unreadable_tags'], 0)
            self.assertEqual(metadata.cached('during-tag-read'), {'ok': True})

    def test_failed_scan_preserves_previous_ownership_and_releases_writes(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            (music / 'one.mp3').write_bytes(b'fixture')
            writer, metadata = self.stores(directory)
            writer.db.execute('INSERT INTO files VALUES(?,?,?,?,?)', ('previous.mp3', 1, 1, json.dumps({'owned': True}), 'previous'))
            writer.db.commit()

            def walk(*args, **kwargs):
                yield str(music), [], ['one.mp3']
                raise OSError('NAS unavailable')

            with patch.dict(sys.modules, {'mutagen': SimpleNamespace(File=lambda *a, **k: SimpleNamespace(tags={}))}), patch('hitdiscovery.inventory.os.walk', side_effect=walk):
                with self.assertRaisesRegex(OSError, 'NAS unavailable'):
                    scan_files(writer, [str(music)])
            self.assertIsNotNone(writer.db.execute("SELECT 1 FROM files WHERE path='previous.mp3'").fetchone())
            metadata.cache('after-failed-scan', {})

    def test_failed_scan_after_committed_batch_preserves_prior_ownership(self):
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            music = directory / 'music'
            music.mkdir()
            files = [f'{i:03d}.mp3' for i in range(256)]
            for item in files:
                (music / item).write_bytes(b'fixture')
            writer, metadata = self.stores(directory)
            writer.db.execute('INSERT INTO files VALUES(?,?,?,?,?)',
                              ('previous.mp3', 1, 1, json.dumps({'owned': True}), 'previous'))
            writer.db.commit()

            def walk(*args, **kwargs):
                yield str(music), [], files
                raise OSError('NAS unavailable after committed batch')

            with patch.dict(sys.modules, {'mutagen': SimpleNamespace(File=lambda *a, **k: SimpleNamespace(tags={}))}), patch('hitdiscovery.inventory.os.walk', side_effect=walk):
                with self.assertRaisesRegex(OSError, 'after committed batch'):
                    scan_files(writer, [str(music)])
            self.assertEqual(writer.db.execute("SELECT seen FROM files WHERE path='previous.mp3'").fetchone()[0], 'previous')
            self.assertEqual(writer.db.execute('SELECT COUNT(*) FROM files').fetchone()[0], 251,
                             'Only the completed 250-file batch is durable; failure must not prune prior ownership')
            self.assertFalse(writer.db.in_transaction)
            metadata.cache('after-partial-committed-scan', {'ok': True})
            self.assertEqual(metadata.cached('after-partial-committed-scan'), {'ok': True})


class MetadataCacheContentionTests(unittest.TestCase):
    def test_busy_optional_response_does_not_silently_drop_mandatory_selection(self):
        with tempfile.TemporaryDirectory() as name:
            path = Path(name) / 'discovery.sqlite3'
            writer, caller = Store(path), Store(path)
            self.addCleanup(writer.db.close)
            self.addCleanup(caller.db.close)
            caller.db.execute('PRAGMA busy_timeout=0')
            writer.db.execute('INSERT INTO audit(time,event,payload) VALUES(?,?,?)', ('now', 'busy', '{}'))
            self.assertFalse(caller.cache_response('provider-url', {'optional': True}))
            selection = {'selection': 'must-remain-durable'}
            with self.assertRaises(sqlite3.OperationalError) as raised:
                caller.cache('arrify-selection:fixture', selection)
            self.assertIn(raised.exception.sqlite_errorcode & 255, (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED))
            caller.db.rollback()
            self.assertIsNone(caller.cached('arrify-selection:fixture'))
            writer.db.rollback()
            caller.cache('arrify-selection:fixture', selection)
            self.assertEqual(caller.cached('arrify-selection:fixture'), selection)

    def test_busy_optional_cache_preserves_caller_transaction_and_can_retry(self):
        with tempfile.TemporaryDirectory() as name:
            path = Path(name) / 'discovery.sqlite3'
            caller = Store(path)
            self.addCleanup(caller.db.close)
            caller.db.execute('INSERT INTO audit(time,event,payload) VALUES(?,?,?)', ('now', 'uncommitted', '{}'))
            self.assertFalse(caller.cache_response('provider-url', {'value': 1}))
            self.assertTrue(caller.db.in_transaction)
            caller.db.rollback()
            self.assertEqual(caller.db.execute('SELECT COUNT(*) FROM audit').fetchone()[0], 0)
            self.assertTrue(caller.cache_response('provider-url', {'value': 2}))
            self.assertEqual(caller.cached('provider-url'), {'value': 2})

    def test_optional_cache_does_not_hide_database_errors(self):
        with tempfile.TemporaryDirectory() as name:
            store = Store(Path(name) / 'discovery.sqlite3')
            self.addCleanup(store.db.close)
            store.db.execute('DROP TABLE cache')
            store.db.commit()
            with self.assertRaisesRegex(sqlite3.OperationalError, 'no such table'):
                store.cache_response('provider-url', {})

    def test_memory_store_response_cache_uses_its_existing_database(self):
        store = Store(':memory:')
        self.addCleanup(store.db.close)
        self.assertTrue(store.cache_response('provider-url', {'ok': True}))
        self.assertEqual(store.cached('provider-url'), {'ok': True})

    def test_deployed_transport_returns_success_when_provider_cache_is_busy(self):
        source = Path(__file__).resolve().parents[1] / 'request-bridge/deploy-overrides/metadata_transport.py'
        spec = importlib.util.spec_from_file_location('metadata_transport_contention_fixture', source)
        transport = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(transport)
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            path = root / 'discovery.sqlite3'
            writer = Store(path)
            self.addCleanup(writer.db.close)
            seen = []
            outer = self

            class ObservedStore(Store):
                def cache_response(self, key, payload):
                    # The provider's cross-process flock must be available
                    # even while this request encounters a busy SQLite writer.
                    with (root / 'metadata/provider.lock').open('a') as lock:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        fcntl.flock(lock, fcntl.LOCK_UN)
                    value = super().cache_response(key, payload)
                    seen.append(value)
                    return value

            store = ObservedStore(path)
            self.addCleanup(store.db.close)
            writer.db.execute('INSERT INTO audit(time,event,payload) VALUES(?,?,?)', ('now', 'busy', '{}'))

            class Response:
                def __enter__(self): return self
                def __exit__(self, *args): pass
                def read(self, *args): return b'{"id":"verified-provider-response"}'

            with patch.object(transport, 'ROOT', root / 'metadata'), patch.object(transport, 'urlopen', return_value=Response()):
                result = transport.fetch_json('https://musicbrainz.org/ws/2/recording/fixture?fmt=json', store=store)
                outer.assertEqual(result, {'id': 'verified-provider-response'})
                outer.assertEqual(transport.snapshot()['lanes']['lookup']['failures'], 0)
            self.assertEqual(seen, [False])
            writer.db.rollback()
            self.assertTrue(store.cache_response('provider-url', result))

    def test_packaged_request_releases_provider_lock_before_caching(self):
        from hitdiscovery import request_service as service
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            observed = []

            class ObservedStore(Store):
                def cache_response(self, key, payload):
                    acquired = service.network_lock.acquire(blocking=False)
                    if acquired: service.network_lock.release()
                    observed.append(acquired)
                    return super().cache_response(key, payload)

            class Response:
                def __enter__(self): return self
                def __exit__(self, *args): pass
                def read(self, *args): return b'{"recordings":[]}'

            def catalog(query, get, offset):
                get('recording/', query='fixture')
                return {'items': [], 'next_offset': None}

            with patch.object(service, 'ROOT', root), patch.object(service, 'Store', ObservedStore), patch.object(service, 'catalog', side_effect=catalog), patch.object(service, 'urlopen', return_value=Response()):
                result = service.search(SimpleNamespace(data=root, contact='https://example.invalid'), 'fixture')
            self.assertEqual(result['items'], [])
            self.assertEqual(observed, [True])

    def test_invalid_provider_response_keeps_retry_cooldown(self):
        source = Path(__file__).resolve().parents[1] / 'request-bridge/deploy-overrides/metadata_transport.py'
        spec = importlib.util.spec_from_file_location('metadata_transport_invalid_fixture', source)
        transport = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(transport)

        class Response:
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def read(self, *args): return b'{"error":"invalid provider response"}'

        with tempfile.TemporaryDirectory() as name, patch.object(transport, 'ROOT', Path(name)), patch.object(transport, 'urlopen', return_value=Response()), patch.object(transport.time, 'sleep'):
            with self.assertRaises(transport.Deferred):
                transport.fetch_json('https://musicbrainz.org/ws/2/recording/fixture?fmt=json', deadline=transport.time.monotonic() + 100)
            self.assertEqual(transport.snapshot()['lanes']['lookup']['failures'], 3)


if __name__ == '__main__':
    unittest.main()
