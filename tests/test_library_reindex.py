import sqlite3
import tempfile
import threading
import unittest
from types import SimpleNamespace

from app.browse import Browse
from app.library import Library
from app.catalog_engine import SCHEMA


class ReindexTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.db=sqlite3.connect(':memory:');self.db.row_factory=sqlite3.Row
        self.db.executescript(SCHEMA)
        self.db.execute("INSERT INTO tracks(id,source,relative_path,title,artist,album,extension,mime_type,size,modified_ns) VALUES(1,'nas01','one.mp3','One','Artist','Album','mp3','audio/mpeg',100,1)")
        self.lib=Library.__new__(Library);self.lib.index_lock=threading.RLock()
        self.lib.music=SimpleNamespace(db=self.db,lock=threading.RLock(),dynamic_playlists={})
        self.lib.radio=SimpleNamespace(lock=threading.RLock(),pools={})
        self.lib.reindex()
        self.lib.discovery=Browse(self.tmp.name,self.lib,start=False)

    def tearDown(self):
        self.db.close();self.tmp.cleanup()

    def test_release_year_follows_recording_evidence_and_file_version(self):
        self.assertNotIn('release_year', self.lib.track(1))
        self.lib.discovery.tags[1] = (1, {'year': 1985, 'date_source': 'original'})
        self.lib.reindex()
        self.assertEqual(self.lib.track(1)['release_year'], 1985)
        self.lib.metadata = SimpleNamespace(snapshot=lambda: {
            1: {'modified': 1, 'source': 'test', 'values': {'year': 1984}}})
        self.lib.reindex()
        self.assertEqual(self.lib.track(1)['release_year'], 1984)
        self.assertEqual(self.lib.track(1)['title'], 'One')
        self.db.execute('UPDATE tracks SET modified_ns=2 WHERE id=1')
        self.lib.reindex()
        self.assertNotIn('release_year', self.lib.track(1))
        self.assertEqual(tuple(self.db.execute('SELECT title,relative_path FROM tracks').fetchone()),
                         ('One', 'one.mp3'))

    def test_unchanged_refresh_preserves_derived_indexes(self):
        catalog=self.lib.radio_index;search=self.lib.search
        self.lib.discovery.page({'kind':'songs'});browse=self.lib.discovery.view()
        self.lib.radio.pools['sentinel']=catalog
        self.lib.reindex()
        self.assertIs(self.lib.radio_index,catalog);self.assertIs(self.lib.search,search)
        self.assertIs(self.lib.discovery.view(),browse)
        self.assertIs(self.lib.radio.pools['sentinel'],catalog)

    def test_audited_recording_date_preserves_compilation_edition_and_catalog_identity(self):
        from app.recording_dates import identity
        self.db.execute("INSERT INTO track_metadata(track_id,year,source_type,confidence,file_modified_ns,updated_at) VALUES(1,'2001','embedded',95,1,1)")
        self.lib.reindex()
        before=dict(self.lib.track(1))
        result=dict(policy=1,state='verified',modified=1,identity=identity(before),year=1985,
                    original_release_date='1985-02-19',confidence=95,
                    recording_id='12345678-1234-1234-1234-123456789abc',
                    source='https://musicbrainz.org/recording/12345678-1234-1234-1234-123456789abc')
        self.lib.metadata=SimpleNamespace(snapshot=lambda:{},date_audit=SimpleNamespace(snapshot=lambda:{1:result}))
        self.lib.reindex()
        track=self.lib.track(1)
        self.assertEqual(track['release_year'],1985)
        self.assertEqual(track['edition_year'],2001)
        self.assertEqual(self.lib.albums[track['album_id']]['year'],'2001')
        self.assertEqual((track['id'],track['title'],track['album_id']),(before['id'],before['title'],before['album_id']))
        self.assertEqual(self.db.execute('SELECT year FROM track_metadata WHERE track_id=1').fetchone()[0],'2001')
        self.lib.metadata.snapshot=lambda:{1:{'modified':1,'source':'manual','values':{'year':1984}}}
        self.lib.metadata.manual_recording_years=lambda:{1}
        self.lib.reindex()
        self.assertEqual(self.lib.track(1)['release_year'],1984)
        self.assertEqual(self.lib.albums[track['album_id']]['year'],'2001')
        self.db.execute('UPDATE tracks SET modified_ns=2 WHERE id=1')
        self.lib.reindex()
        self.assertNotIn('release_year',self.lib.track(1))

    def test_changed_track_and_removed_track_replace_indexes(self):
        old=self.lib.discovery.view()
        self.db.execute("UPDATE tracks SET title='New title' WHERE id=1")
        self.lib.reindex()
        self.assertIsNot(self.lib.discovery.view(),old)
        self.assertEqual(self.lib.discovery.page({})['tracks'][0]['title'],'New title')
        self.db.execute('UPDATE tracks SET available=0 WHERE id=1');self.lib.reindex()
        self.assertEqual(self.lib.discovery.page({})['total'],0)

    def test_membership_only_change_rebuilds_hits(self):
        old=self.lib.radio_index
        self.db.execute("INSERT INTO playlists VALUES('hits','Hits','',0)")
        self.db.execute("INSERT INTO playlist_tracks VALUES('hits',1,0)")
        self.lib.reindex()
        self.assertIsNot(self.lib.radio_index,old)
        self.assertEqual(self.lib.radio_index.hits[1],1)

    def test_metadata_and_quality_changes_are_not_hidden_by_cache(self):
        self.lib.discovery.page({})
        self.lib.metadata=SimpleNamespace(snapshot=lambda:{1:{'modified':1,'source':'test','values':{'genres':['jazz'],'year':1970}}})
        self.lib.reindex()
        self.assertEqual(self.lib.discovery.page({'genre':'jazz','decade':'1970'})['total'],1)
        self.db.execute("INSERT INTO track_technical VALUES(1,1,0,1,'flac',0)")
        self.lib.reindex()
        self.assertEqual(self.lib.discovery.page({})['tracks'][0]['quality'],'Lossless')


if __name__=='__main__':unittest.main()
