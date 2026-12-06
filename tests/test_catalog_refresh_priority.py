"""Playlist refresh cannot queue current playback behind unrelated file/CPU work."""
import copy,json,sqlite3,tempfile,threading,time,unittest
from pathlib import Path
from unittest.mock import patch
from app.catalog_engine import Catalog
from app.errors import CatalogError

class CatalogRefreshFixture:
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup);self.root=Path(self.temp.name);self.music=self.root/'music';self.music.mkdir();self.audio=self.music/'Song.wav';self.audio.write_bytes(b'fixture audio bytes')
        self.path=str(self.root/'catalog.db');self.file=self.root/'playlists.json';self.definition()
        self.catalog=Catalog(self.path,{'local':str(self.music)},playlists_file=str(self.file));self.addCleanup(self.catalog.db.close)
        st=self.audio.stat();self.catalog.db.execute('INSERT INTO tracks VALUES(1,?,?,?,?,?,?,?,?,?,1)',('local','Song.wav','Song','Artist','Album','.wav','audio/wav',st.st_size,st.st_mtime_ns));self.catalog._refresh_playlists()
    def definition(self,name='Before',weight=1):
        self.file.write_text(json.dumps([{'slug':'channel','name':name,'description':'','section':'channels','tracks':[{'title':'Song','artists':['Artist'],'weight':weight}]}]))
    def view(self):
        with self.catalog.lock:
            return {'playlists':[tuple(r) for r in self.catalog.db.execute('SELECT * FROM playlists ORDER BY slug')],'tracks':[tuple(r) for r in self.catalog.db.execute('SELECT * FROM playlist_tracks ORDER BY position')],'definitions':copy.deepcopy(self.catalog.playlist_definitions),'artists':copy.deepcopy(self.catalog.radio_artists),'weights':copy.deepcopy(self.catalog.channel_weights)}
    def worker(self,call):
        errors=[];done=threading.Event()
        def run():
            try:call()
            except BaseException as e:errors.append(e)
            finally:done.set()
        thread=threading.Thread(target=run);thread.start();return thread,done,errors
    def held_work_allows_current_lookup(self,method):
        entered,release=threading.Event(),threading.Event();original=getattr(self.catalog,method)
        def held(*args,**kwargs):
            entered.set()
            if not release.wait(3):raise AssertionError('Fixture refresh gate not released')
            return original(*args,**kwargs)
        with patch.object(self.catalog,method,side_effect=held):
            refresh,finished,errors=self.worker(self.catalog._refresh_playlists)
            try:
                self.assertTrue(entered.wait(1),'Reach actual definition/matching boundary')
                lookup,lookup_done,lookup_errors=self.worker(lambda:self.catalog._track_file(1))
                try:self.assertTrue(lookup_done.wait(.5),'Current playback lookup must complete BEFORE unrelated refresh work is released')
                finally:release.set();lookup.join(2)
                self.assertEqual(lookup_errors,[])
            finally:release.set();refresh.join(3)
            self.assertTrue(finished.is_set());self.assertEqual(errors,[])

class CatalogRefreshPriorityTests(CatalogRefreshFixture, unittest.TestCase):
    def test_current_file_lookup_completes_while_definition_read_is_held(self):self.held_work_allows_current_lookup('_load_playlists')
    def test_current_file_lookup_completes_while_matching_is_held(self):self.held_work_allows_current_lookup('_playlist_match')
    def test_same_connection_and_external_writes_during_matching_never_publish_stale_tracks(self):
        for external in (False,True):
            with self.subTest(external=external):
                self.catalog.db.execute("UPDATE tracks SET title='Song' WHERE id=1");self.catalog._refresh_playlists();original=self.catalog._playlist_match;changed=False
                other=sqlite3.connect(self.path,isolation_level=None,timeout=0)
                def matching(*args):
                    nonlocal changed
                    if not changed:
                        changed=True
                        with self.catalog.lock:(other if external else self.catalog.db).execute("UPDATE tracks SET title='Different' WHERE id=1")
                    return original(*args)
                try:
                    with patch.object(self.catalog,'_playlist_match',side_effect=matching):self.catalog._refresh_playlists()
                finally:other.close()
                self.assertTrue(changed);self.assertEqual(self.view()['tracks'],[])
    def test_matching_failure_preserves_committed_db_and_all_memory_views(self):
        before=self.view();self.definition('After',9)
        with patch.object(self.catalog,'_playlist_match',side_effect=RuntimeError('fixture compute failure')):
            with self.assertRaisesRegex(RuntimeError,'compute failure'):self.catalog._refresh_playlists()
        self.assertEqual(self.view(),before)
    def test_publish_failure_rolls_back_db_and_preserves_all_memory_views(self):
        before=self.view();self.definition('After',9)
        self.catalog.db.execute("CREATE TRIGGER fail_publish BEFORE INSERT ON playlist_tracks BEGIN SELECT RAISE(ABORT,'fixture publish failure');END")
        with self.assertRaisesRegex(sqlite3.IntegrityError,'publish failure'):self.catalog._refresh_playlists()
        self.assertEqual(self.view(),before);self.assertFalse(self.catalog.db.in_transaction)
    def test_concurrent_refreshes_serialize_definition_snapshots_without_blocking_lookup(self):
        entered,release,second_read=threading.Event(),threading.Event(),threading.Event();original=self.catalog._load_playlists;calls=0;guard=threading.Lock()
        def read(*args):
            nonlocal calls
            with guard:calls+=1;number=calls
            if number==1:
                entered.set()
                if not release.wait(3):raise AssertionError('Fixture serialization gate not released')
            else:second_read.set()
            return original(*args)
        with patch.object(self.catalog,'_load_playlists',side_effect=read):
            first,first_done,errors1=self.worker(self.catalog._refresh_playlists)
            try:
                self.assertTrue(entered.wait(1));second,second_done,errors2=self.worker(self.catalog._refresh_playlists)
                self.assertFalse(second_read.wait(.1),'Only one refresh owns definitions/snapshot/compute/publish at a time')
                self.assertEqual(self.catalog._track_file(1)[1],str(self.audio))
            finally:release.set();first.join(3)
            second.join(3);self.assertTrue(first_done.is_set());self.assertTrue(second_done.is_set());self.assertEqual(errors1+errors2,[])
    def test_busy_writer_defers_without_holding_read_lock_or_changing_previous_view(self):
        before=self.view();writer=sqlite3.connect(self.path,isolation_level=None,timeout=0);writer.execute('BEGIN IMMEDIATE')
        try:
            timeout=self.catalog.db.execute('PRAGMA busy_timeout').fetchone()[0]
            started=time.monotonic();self.catalog._refresh_playlists()
            self.assertLess(time.monotonic()-started,.5,'Background writer contention must not inherit the10-second main connection wait')
            self.assertEqual(self.catalog._track_file(1)[1],str(self.audio));self.assertEqual(self.view(),before)
            self.assertEqual(self.catalog.db.execute('PRAGMA busy_timeout').fetchone()[0],timeout)
        finally:writer.rollback();writer.close()
class ObserverConnection:
    """Keep real SQLite behavior while observing one final transaction boundary."""
    def __init__(self,connection,before_begin):self.connection=connection;self.before_begin=before_begin
    @property
    def row_factory(self):return self.connection.row_factory
    @row_factory.setter
    def row_factory(self,value):self.connection.row_factory=value
    def execute(self,sql,*args):
        if sql=='BEGIN IMMEDIATE':self.before_begin()
        return self.connection.execute(sql,*args)
    def __getattr__(self,name):return getattr(self.connection,name)

class CatalogRefreshBoundaryTests(CatalogRefreshFixture, unittest.TestCase):
    def test_continuous_changes_are_bounded_and_never_publish_partial_models(self):
        before=self.view();original=Catalog._playlist_match
        for initial in (False,True):
            with self.subTest(initial=initial):
                calls=0
                def changing(*args):
                    nonlocal calls
                    calls+=1
                    with self.catalog.lock:self.catalog.db.execute("UPDATE tracks SET album=album||'x' WHERE id=1")
                    return original(*args)
                with patch.object(Catalog,'_playlist_match',side_effect=changing):
                    if initial:
                        with self.assertRaisesRegex(CatalogError,'changed during playlist refresh'):Catalog(self.path,{'local':str(self.music)},playlists_file=str(self.file))
                    else:self.catalog._refresh_playlists()
                self.assertEqual(calls,3,'Continuous writes must defer/fail coherently instead of unbounded recomputation')
                self.assertEqual(self.view(),before)
    def test_write_immediately_before_writer_reservation_is_rechecked_inside_transaction(self):
        real_connect=sqlite3.connect
        for external in (False,True):
            with self.subTest(external=external):
                self.catalog.db.execute("UPDATE tracks SET title='Song' WHERE id=1");self.catalog._refresh_playlists()
                other=real_connect(self.path,isolation_level=None,timeout=0);begins=0
                def before_begin():
                    nonlocal begins
                    begins+=1
                    if begins==1:(other if external else self.catalog.db).execute("UPDATE tracks SET title='Different' WHERE id=1")
                def connect(*args,**kwargs):return ObserverConnection(real_connect(*args,**kwargs),before_begin)
                try:
                    with patch('app.catalog_engine.sqlite3.connect',side_effect=connect):self.catalog._refresh_playlists()
                finally:other.close()
                self.assertGreaterEqual(begins,2,'An intervening commit must invalidate matching before publication')
                self.assertEqual(self.view()['tracks'],[])
    def test_busy_backoff_releases_catalog_lock_before_waiting(self):
        writer=sqlite3.connect(self.path,isolation_level=None,timeout=0);writer.execute('BEGIN IMMEDIATE')
        entered,release=threading.Event(),threading.Event()
        def waiting(seconds):
            entered.set()
            if not release.wait(3):raise AssertionError('Fixture backoff gate not released')
        with patch('app.catalog_engine.time.sleep',side_effect=waiting):
            refresh,done,errors=self.worker(self.catalog._refresh_playlists)
            try:
                self.assertTrue(entered.wait(1));lookup,lookup_done,lookup_errors=self.worker(lambda:self.catalog._track_file(1))
                try:self.assertTrue(lookup_done.wait(.5),'Playback must run while refresh is backing off a busy writer')
                finally:writer.rollback();release.set();lookup.join(2)
                self.assertEqual(lookup_errors,[])
            finally:writer.rollback();release.set();refresh.join(3);writer.close()
            self.assertTrue(done.is_set());self.assertEqual(errors,[])
    def test_database_and_memory_remain_previous_view_until_publication_commits(self):
        before=self.view();self.definition('After',7);real_connect=sqlite3.connect;observed=[];test=self
        class CommitObserver(ObserverConnection):
            publishing=False
            def execute(self,sql,*args):
                if sql=='BEGIN IMMEDIATE':self.publishing=True
                if sql=='COMMIT' and self.publishing:
                    # The main Catalog connection still sees the previous
                    # committed WAL snapshot during this writer transaction.
                    observed.append(test.view())
                return super().execute(sql,*args)
        def connect(*args,**kwargs):return CommitObserver(real_connect(*args,**kwargs),lambda:None)
        with patch('app.catalog_engine.sqlite3.connect',side_effect=connect):self.catalog._refresh_playlists()
        self.assertEqual(observed,[before]);after=self.view();self.assertEqual(after['playlists'][0][1],'After');self.assertEqual(after['weights'],{'channel':{1:7.0}})
    def test_initial_busy_refresh_waits_outside_playback_lock_then_builds_complete_view(self):
        writer=sqlite3.connect(self.path,isolation_level=None,timeout=0,check_same_thread=False);begun=threading.Event();real_load=Catalog._load_playlists;real_connect=sqlite3.connect;locked=False;result=[]
        def load(filename):
            nonlocal locked
            if not locked:writer.execute('BEGIN IMMEDIATE');locked=True
            return real_load(filename)
        def before_begin():begun.set()
        def connect(*args,**kwargs):
            value=real_connect(*args,**kwargs)
            return ObserverConnection(value,before_begin) if kwargs.get('uri') else value
        with patch.object(Catalog,'_load_playlists',side_effect=load),patch('app.catalog_engine.sqlite3.connect',side_effect=connect):
            thread,done,errors=self.worker(lambda:result.append(Catalog(self.path,{'local':str(self.music)},playlists_file=str(self.file))))
            try:
                self.assertTrue(begun.wait(1));self.assertFalse(done.is_set(),'A busy initial view cannot be returned as a partially initialized Catalog')
                self.assertEqual(self.catalog._track_file(1)[1],str(self.audio))
            finally:writer.rollback();thread.join(3);writer.close()
        self.assertTrue(done.is_set());self.assertEqual(errors,[]);self.assertEqual(len(result),1)
        created=result[0];self.addCleanup(created.db.close)
        self.assertTrue(created._playlists_ready);self.assertEqual(created.radio_artists,{1:'artist'});self.assertEqual(created.channel_weights,{'channel':{1:1.0}})
        self.assertEqual(created.db.execute('SELECT track_id FROM playlist_tracks').fetchone()[0],1)
    def test_initial_busy_budget_exhaustion_returns_no_object_and_closes_main_connection(self):
        before=self.view();real_load=Catalog._load_playlists;real_connect=sqlite3.connect;writer=real_connect(self.path,isolation_level=None,timeout=0);locked=False;clock=[0.0];connections=[]
        def load(filename):
            nonlocal locked
            if not locked:writer.execute('BEGIN IMMEDIATE');locked=True
            return real_load(filename)
        def connect(*args,**kwargs):
            value=real_connect(*args,**kwargs)
            if not kwargs.get('uri'):connections.append(value)
            return value
        def sleep(seconds):clock[0]+=seconds
        try:
            with patch.object(Catalog,'_load_playlists',side_effect=load),patch('app.catalog_engine.sqlite3.connect',side_effect=connect),patch('app.catalog_engine.time.monotonic',side_effect=lambda:clock[0]),patch('app.catalog_engine.time.sleep',side_effect=sleep):
                with self.assertRaisesRegex(CatalogError,'refresh is busy'):Catalog(self.path,{'local':str(self.music)},playlists_file=str(self.file))
        finally:writer.rollback();writer.close()
        self.assertGreaterEqual(clock[0],10);self.assertLessEqual(clock[0],10.01);self.assertEqual(self.view(),before)
        self.assertEqual(len(connections),1)
        with self.assertRaises(sqlite3.ProgrammingError):connections[0].execute('SELECT 1')

if __name__=='__main__':unittest.main()
