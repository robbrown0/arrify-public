"""Playback reads must not wait for an unrelated catalog writer to publish."""
import sqlite3
import tempfile
import threading
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from app.catalog_engine import Catalog
from app.catalog_lookup import observe_lookup
from app.errors import CatalogError


class CatalogPlaybackSnapshotTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.music = self.root / 'music'
        self.music.mkdir()
        self.audio = self.music / 'Song.wav'
        with wave.open(str(self.audio), 'wb') as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(8000)
            audio.writeframes(b'\0\0' * 8000)
        self.catalog = Catalog(str(self.root / 'catalog.db'), {'local': str(self.music)})
        self.addCleanup(self.catalog.db.close)
        st = self.audio.stat()
        self.catalog.db.execute('INSERT INTO tracks VALUES(1,?,?,?,?,?,?,?,?,?,1)',
                                ('local', 'Song.wav', 'Song', 'Artist', 'Album',
                                 '.wav', 'audio/wav', st.st_size, st.st_mtime_ns))

    def test_actual_scan_transaction_cannot_block_current_playback_lookup(self):
        self.held_publication_allows_playback(self.catalog.scan)

    def test_actual_metadata_transaction_cannot_block_current_playback_lookup(self):
        tags = SimpleNamespace(title='Fixture Song', artist='Fixture Performer',
                               album='Fixture Album', albumartist='Fixture Performer',
                               track='1', disc='1', year='2000')
        with patch('app.catalog_engine.TinyTag.get', return_value=tags):
            self.held_publication_allows_playback(self.catalog.refresh_metadata)

    def held_publication_allows_playback(self, publish):
        entered, release, looked_up = threading.Event(), threading.Event(), threading.Event()
        errors = []
        database = self.catalog.db

        class HeldCommit:
            def execute(self, sql, *args):
                if sql == 'COMMIT' and database.in_transaction:
                    entered.set()
                    if not release.wait(5):
                        raise AssertionError('Release scan publication fixture')
                return database.execute(sql, *args)

            def __getattr__(self, name):
                return getattr(database, name)

        self.catalog.db = HeldCommit()

        def scan():
            try:
                publish()
            except BaseException as error:
                errors.append(error)

        def lookup():
            try:
                self.assertEqual(self.catalog._track_file(1)[1], str(self.audio))
            except BaseException as error:
                errors.append(error)
            finally:
                looked_up.set()

        writer = threading.Thread(target=scan)
        reader = threading.Thread(target=lookup)
        writer.start()
        try:
            self.assertTrue(entered.wait(2), 'Reach real scan write transaction before COMMIT')
            reader.start()
            self.assertTrue(looked_up.wait(.75),
                            'Playback must finish while scan still holds its catalog lock and SQL writer')
        finally:
            release.set()
            writer.join(5)
            if reader.ident is not None:
                reader.join(5)
        self.assertFalse(writer.is_alive() or reader.is_alive())
        self.assertEqual(errors, [])

    def test_uncommitted_availability_is_not_exposed_then_commit_takes_effect(self):
        writer = sqlite3.connect(self.root / 'catalog.db', isolation_level=None)
        self.addCleanup(writer.close)
        writer.execute('BEGIN IMMEDIATE')
        writer.execute('UPDATE tracks SET available=0 WHERE id=1')
        self.assertEqual(self.catalog._track_file(1)[1], str(self.audio))
        writer.execute('COMMIT')
        with self.assertRaises(CatalogError):
            self.catalog._track_file(1)

    def extra_source(self, name, relative):
        self.catalog.extra_root = str(self.root / 'extra')
        Path(self.catalog.extra_root).mkdir(exist_ok=True)
        self.catalog.db.execute('INSERT INTO extra_sources VALUES(?,?,0)', (name, relative))

    def test_unrelated_extra_source_is_never_resolved_for_current_track(self):
        self.extra_source('unrelated', 'slow-mount')
        with patch.object(self.catalog, '_extra_path',
                          side_effect=AssertionError('Unrelated mount must not delay this song')):
            self.assertEqual(self.catalog._track_file(1)[1], str(self.audio))

    def test_committed_source_removal_is_seen_on_the_next_lookup(self):
        self.extra_source('extra', 'folder')
        folder = Path(self.catalog.extra_root) / 'folder'
        folder.mkdir()
        audio = folder / self.audio.name
        audio.write_bytes(self.audio.read_bytes())
        self.catalog.db.execute("UPDATE tracks SET source='extra' WHERE id=1")
        real_connect = sqlite3.connect
        catalog = self.catalog
        removed = []

        class RemoveAfterTrackRead:
            def __init__(self, connection):
                self.connection = connection

            @property
            def row_factory(self):
                return self.connection.row_factory

            @row_factory.setter
            def row_factory(self, value):
                self.connection.row_factory = value

            def execute(self, sql, *args):
                if sql.startswith('SELECT relative_path FROM extra_sources') and not removed:
                    catalog.db.execute("DELETE FROM extra_sources WHERE name='extra'")
                    removed.append(True)
                return self.connection.execute(sql, *args)

            def __getattr__(self, name):
                return getattr(self.connection, name)

        with patch('app.catalog_engine.sqlite3.connect',
                   side_effect=lambda *a, **k: RemoveAfterTrackRead(real_connect(*a, **k))):
            self.assertEqual(self.catalog._track_file(1)[1], str(audio))
        self.assertEqual(removed, [True])
        with self.assertRaises(CatalogError):
            self.catalog._track_file(1)

    def test_snapshot_is_closed_before_filesystem_resolution(self):
        writer = sqlite3.connect(self.root / 'catalog.db', isolation_level=None, timeout=0)
        self.addCleanup(writer.close)
        realpath = __import__('os').path.realpath
        checkpoints = []

        def resolve(path, *args, **kwargs):
            result = writer.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()
            checkpoints.append(result[0])
            return realpath(path, *args, **kwargs)

        with patch('app.catalog_engine.os.path.realpath', side_effect=resolve):
            self.catalog._track_file(1)
        self.assertTrue(checkpoints)
        self.assertEqual(set(checkpoints), {0}, 'Path work must not retain a WAL reader')

    def test_invalid_extra_override_preserves_base_and_escape_is_rejected(self):
        self.extra_source('local', '../outside')
        self.assertEqual(self.catalog._track_file(1)[1], str(self.audio))
        outside = self.root / 'Outside.wav'
        outside.write_bytes(self.audio.read_bytes())
        (self.music / 'escape.wav').symlink_to(outside)
        for relative in ('../Outside.wav', 'escape.wav'):
            with self.subTest(relative=relative):
                self.catalog.db.execute('UPDATE tracks SET relative_path=? WHERE id=1', (relative,))
                with self.assertRaises(CatalogError):
                    self.catalog._track_file(1)

    def test_failed_read_never_creates_an_empty_replacement_database(self):
        missing = self.root / 'missing.db'
        self.catalog.database_path = str(missing)
        with self.assertRaises(sqlite3.OperationalError):
            self.catalog._track_file(1)
        self.assertFalse(missing.exists())

    def test_telemetry_distinguishes_reader_open_from_legacy_writer_lock_wait(self):
        stages = []
        with observe_lookup(stages.append):
            self.catalog._track_file(1)
        self.assertIn('lookup-open', stages)
        self.assertNotIn('lookup-lock', stages)


if __name__ == '__main__':
    unittest.main()
