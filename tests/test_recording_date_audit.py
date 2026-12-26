import contextlib
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import unittest
import urllib.parse
from types import SimpleNamespace
from unittest.mock import patch

from app.metadata import Metadata
from app.recording_dates import identity, matches, project, recording_hint, variants
from app.release_year import display_title, recording_year

RID = '12345678-1234-1234-1234-123456789abc'


class RecordingDateAuditTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.file = Path(self.temp.name)/'song.mp3'
        self.file.write_bytes(b'original media, never retagged')
        self.modified = self.file.stat().st_mtime_ns
        self.track = dict(id=1, title='Song', artist='Artist', album='Greatest Hits', year='2001', edition_year=2001)
        self.db = sqlite3.connect(':memory:')
        self.db.execute('CREATE TABLE tracks(id,modified_ns,available,title,year)')
        self.db.execute('INSERT INTO tracks VALUES(?,?,1,?,?)', (1,self.modified,'Song','2001'))
        self.lib = SimpleNamespace(index_lock=threading.RLock(), tracks={1:self.track}, track=lambda tid:self.track,
            music=SimpleNamespace(lock=threading.RLock(),db=self.db,_track_file=lambda tid:({'modified_ns':self.modified},str(self.file))),
            discovery=SimpleNamespace(lock=threading.RLock(),tags={1:(self.modified,{'year':2001,'date_source':'release-tag','genres':['other']})}))
        self.tag = SimpleNamespace(duration=180, other={})
        self.record = dict(id=RID,title='Song',length=180000,**{'artist-credit':[{'name':'Artist'}],'first-release-date':'1985-02-19'})
        self.calls = []
        def fetch(url):
            self.calls.append(url)
            return {'recordings':[self.record]} if '/recording/?' in url else self.record
        self.m = Metadata(self.temp.name,self.lib,fetch)
        self.audit = self.m.date_audit

    def tearDown(self):
        self.db.close()
        self.temp.cleanup()

    def row(self):
        with contextlib.closing(self.m.connect()) as db:
            raw = db.execute('SELECT payload FROM recording_date_audit WHERE id=1').fetchone()
        return json.loads(raw[0]) if raw else None

    def run_audit(self):
        self.audit.seed()
        with patch('tinytag.TinyTag.get', return_value=self.tag): self.assertTrue(self.audit.step())
        return self.row()

    def test_original_recording_year_separate_from_compilation_and_immutable_media(self):
        before = self.file.read_bytes()
        result = self.run_audit()
        self.assertEqual(result['state'],'verified')
        self.assertEqual(result['original_release_date'],'1985-02-19')
        shown = dict(self.track)
        project(shown,result,self.modified)
        shown['release_year'] = recording_year(shown,{'year':2001,'date_source':'release-tag'})
        self.assertEqual(display_title(shown),'Song (1985)')
        self.assertEqual(shown['edition_year'],2001)
        self.assertEqual(shown['year'],'2001')
        self.assertEqual(self.m.overrides,{})
        self.assertEqual(self.db.execute('SELECT title,year FROM tracks').fetchone(),('Song','2001'))
        self.assertEqual(self.file.read_bytes(),before)
        self.assertEqual(self.file.stat().st_mtime_ns,self.modified)
        self.assertTrue(self.m.changed)
        with contextlib.closing(self.m.connect()) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM metadata_audit WHERE action='recording-date-audit'").fetchone()[0],1)

    def test_date_lookup_uses_release_context_and_duration_without_genre_calls(self):
        proposal,_ = self.m.lookup(self.track,self.tag,date_only=True)
        self.assertEqual(proposal['values'],{'year':1985})
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.calls[0]).query)['query'][0]
        self.assertIn('release:"Greatest Hits"',query)
        self.assertIn('dur:[177000 TO 183000]',query)
        self.assertFalse(any('/artist/' in url or 'genres' in url for url in self.calls))

    def test_date_search_preserves_apostrophe_in_song_title(self):
        self.track['title']="Don't You (Forget About Me)"
        self.record['title']=self.track['title']
        self.m.lookup(self.track,self.tag,date_only=True)
        query=urllib.parse.parse_qs(urllib.parse.urlsplit(self.calls[0]).query)['query'][0]
        self.assertIn('recording:"Don\'t You (Forget About Me)"',query)

    def test_bounded_cache_reuses_background_provider_results(self):
        self.m.lookup(self.track,self.tag,date_only=True)
        count = len(self.calls)
        self.m.lookup(self.track,self.tag,date_only=True)
        self.assertEqual(len(self.calls),count)

    def test_no_album_release_fallback_when_recording_date_is_missing(self):
        self.record.pop('first-release-date')
        self.record['releases'] = [{'date':'2001'}]
        result = self.run_audit()
        self.assertEqual(result['state'],'review')
        shown = dict(self.track,catalog_year=2001,catalog_date_source='researched')
        project(shown,result,self.modified)
        self.assertIsNone(recording_year(shown,{'year':2001,'date_source':'original'}))

    def test_invalid_or_future_recording_date_is_not_applied(self):
        for date in ('1985-02-30','9999','1985 text'):
            with self.subTest(date=date):
                self.record['first-release-date'] = date
                self.m.fetch = lambda url: {'recordings':[self.record]} if '/recording/?' in url else self.record
                with contextlib.closing(self.m.connect()) as db:
                    db.execute('DELETE FROM metadata_fetch_cache');db.commit()
                proposal,_ = self.m.lookup(self.track,self.tag,date_only=True)
                self.assertIsNone(proposal)

    def test_remaster_retains_original_recording_date(self):
        self.track['title'] = 'Song (2005 Remaster)'
        self.assertEqual(self.run_audit()['year'],1985)

    def test_rerecording_uses_its_own_first_release(self):
        self.track['album'] = 'Greatest Hits (Re-recorded)'
        self.record['disambiguation'] = 're-recorded 2011'
        self.record['first-release-date'] = '2011-01-01'
        self.assertEqual(self.run_audit()['year'],2011)

    def test_live_performance_first_release_is_not_original_studio_or_performance_year(self):
        self.track['album'] = 'Live at Central Park'
        self.record['disambiguation'] = 'live, 1981-09-19: Central Park'
        self.record['first-release-date'] = '1982-02'
        self.assertEqual(self.run_audit()['year'],1982)

    def test_unmarked_studio_track_does_not_take_radio_edit_date(self):
        self.record['disambiguation'] = 'radio edit'
        self.assertEqual(self.run_audit()['state'],'review')

    def test_explicit_radio_edit_keeps_its_own_date(self):
        self.track['title'] = 'Song (Radio Edit)'
        self.record['disambiguation'] = 'radio edit'
        self.record['first-release-date'] = '1987'
        self.assertEqual(self.run_audit()['year'],1987)

    def test_live_word_in_composition_title_is_not_a_performance_marker(self):
        track = {**self.track,'title':'Live and Let Die','album':'Album'}
        record = {**self.record,'title':'Live and Let Die'}
        self.assertTrue(matches(track,record))
        self.assertFalse(matches(track,{**record,'disambiguation':'live'}))
        self.assertEqual(variants('Live and Let Die'),set())

    def test_other_performer_and_video_are_not_accepted(self):
        self.assertFalse(matches(self.track,{**self.record,'artist-credit':[{'name':'Cover Artist'}]}))
        self.assertFalse(matches(self.track,{**self.record,'video':True}))

    def test_unknown_performer_does_not_start_external_date_research(self):
        proposal,_=self.m.lookup({**self.track,'artist':'Unknown artist'},self.tag,date_only=True)
        self.assertIsNone(proposal);self.assertFalse(self.calls)

    def test_weak_old_proposal_is_not_promoted_to_strong_recording_hint(self):
        self.tag.duration = 0
        self.m.jobs[1] = dict(modified=self.modified,proposal=dict(recording_id=RID,url='https://musicbrainz.org/recording/'+RID,confidence=75))
        self.assertEqual(self.run_audit()['state'],'review')

    def test_conflicting_embedded_and_prior_ids_need_review(self):
        self.tag.other = {'musicbrainz_recordingid':[RID]}
        proposal,_ = self.m.lookup(self.track,self.tag,date_only=True,recording_hint='12345678-1234-1234-1234-123456789abd')
        self.assertIsNone(proposal)
        self.assertFalse(self.calls)

    def test_manual_authority_conflict_preserved_for_review(self):
        self.m.overrides[1] = dict(modified=self.modified,values={'year':1984,'genres':['rock']},confidence=100,source='https://label.example/record')
        result = self.run_audit()
        self.assertEqual(result['state'],'review');self.assertFalse(result['withhold'])
        self.assertEqual(self.m.overrides[1]['values'],{'year':1984,'genres':['rock']})

    def test_legacy_manually_accepted_year_is_kept_even_without_confidence_100(self):
        self.m.overrides[1]=dict(modified=self.modified,values={'year':1984},confidence=95,source='https://musicbrainz.org/recording/'+RID)
        self.m.jobs[1]=dict(modified=self.modified,state='applied',automatic=False,proposal={'values':{'year':1984}})
        result=self.run_audit()
        self.assertEqual(result['state'],'review');self.assertFalse(result['withhold'])

    def test_manual_date_chosen_during_lookup_is_not_replaced(self):
        fetch=self.m.fetch
        def edit_during_lookup(url):
            self.m.overrides[1]=dict(modified=self.modified,values={'year':1984},confidence=95,manual_year=True,source='manual')
            return fetch(url)
        self.m.fetch=edit_during_lookup
        result=self.run_audit()
        self.assertEqual(result['state'],'review');self.assertFalse(result['withhold'])

    def test_manual_presentation_precedes_a_previous_automated_audit(self):
        shown=dict(self.track,catalog_year=1984,recording_date_manual_override=True,
                   recording_date_source='recording-audit',recording_release_date='1985')
        self.assertEqual(recording_year(shown,{}),1984)

    def test_existing_manual_rejection_is_not_silently_overridden(self):
        self.m.jobs[1]={'modified':self.modified,'state':'rejected'}
        result=self.run_audit()
        self.assertEqual(result['state'],'review');self.assertFalse(result['withhold'])
        self.assertFalse(self.calls)

    def test_changed_file_or_track_cannot_publish_stale_year(self):
        result = self.run_audit()
        for track,modified in (({**self.track,'title':'Next song'},self.modified),(dict(self.track),self.modified+1)):
            shown = dict(track)
            project(shown,result,modified)
            self.assertNotIn('recording_release_date',shown)

    def test_new_snapshot_cannot_be_overwritten_by_old_inflight_result(self):
        self.audit.seed();old = self.row()
        self.track['title'] = 'Changed recording'
        self.audit.seed();new = self.row()
        self.assertIsNone(self.audit.save({**old,'state':'verified','year':1985}))
        self.assertEqual(self.row()['identity'],new['identity'])
        self.assertEqual(self.row()['state'],'pending')

    def test_provider_failure_is_backed_off_without_setting_a_year(self):
        self.m.fetch = lambda url: (_ for _ in ()).throw(OSError('offline'))
        result = self.run_audit()
        self.assertEqual(result['state'],'failed')
        self.assertGreater(result['next_attempt'],result['updated'])
        self.assertNotIn('year',result)
        self.assertFalse(self.audit.step())

    def test_restart_recovers_unfinished_work_but_does_not_replay_verified_corrections(self):
        self.audit.seed();item=self.row();self.audit.save({**item,'state':'researching'})
        restored = Metadata(self.temp.name,self.lib,self.m.fetch)
        self.assertEqual(self.row()['state'],'pending')
        self.m = restored;self.audit=restored.date_audit
        self.run_audit()
        Metadata(self.temp.name,self.lib,self.m.fetch)
        self.assertFalse(self.audit.step())
        with contextlib.closing(self.m.connect()) as db:
            self.assertEqual(db.execute('SELECT count(*) FROM metadata_audit').fetchone()[0],1)

    def test_oldest_pending_work_precedes_new_retries_regardless_of_id(self):
        jobs = [dict(id=1,state='pending',updated=5000),dict(id=22062,state='pending',updated=10),dict(id=2,state='failed',updated=0)]
        self.assertEqual(Metadata.oldest_pending(jobs)['id'],22062)

    def test_recording_hint_only_accepts_exact_public_recording_urls(self):
        self.assertEqual(recording_hint('https://musicbrainz.org/recording/'+RID),RID)
        for url in ('https://example.com/recording/'+RID,'https://musicbrainz.org/release/'+RID,'https://musicbrainz.org/recording/'+RID+'?x=1'):
            self.assertIsNone(recording_hint(url))

    def test_remix_qualifier_moves_between_title_and_disambiguation_without_losing_identity(self):
        self.track['title']='Song (Remix)'
        self.record['disambiguation']='remix'
        self.record['first-release-date']='1991'
        self.assertEqual(self.run_audit()['year'],1991)

    def test_expired_verified_dates_are_reaudited_using_the_same_recording_hint(self):
        result=self.run_audit()
        with patch('app.recording_dates.time.time',return_value=result['updated']+91*86400):
            self.assertEqual(self.audit.seed(),1)
        queued=self.row()
        self.assertEqual(queued['prior_recording_id'],RID)
        self.assertEqual(queued['state'],'pending')

    def test_verified_year_survives_refresh_and_provider_outage_on_same_file(self):
        result=self.run_audit()
        with patch('app.recording_dates.time.time',return_value=result['updated']+91*86400):self.audit.seed()
        self.assertEqual(self.audit.snapshot()[1]['year'],1985)
        with contextlib.closing(self.m.connect()) as db:
            db.execute('DELETE FROM metadata_fetch_cache');db.commit()
        self.m.fetch=lambda url:(_ for _ in ()).throw(OSError('offline'))
        with patch('tinytag.TinyTag.get',return_value=self.tag):self.audit.step()
        self.assertEqual(self.row()['state'],'failed')
        self.assertEqual(self.audit.snapshot()[1]['year'],1985)
        restored=Metadata(self.temp.name,self.lib,self.m.fetch)
        self.assertEqual(restored.date_audit.snapshot()[1]['year'],1985)

    def test_changed_file_does_not_retain_previous_verified_year(self):
        self.run_audit()
        self.modified+=1
        self.db.execute('UPDATE tracks SET modified_ns=? WHERE id=1',(self.modified,))
        self.audit.seed()
        self.assertNotIn('retained_verified',self.row())
        self.assertNotIn(1,self.audit.snapshot())

    def test_lost_commit_acknowledgement_is_reconciled_without_overwriting_verified_date(self):
        self.audit.seed()
        original=self.audit.save
        def lost(item,**kwargs):
            result=original(item,**kwargs)
            if item['state']=='verified':raise sqlite3.OperationalError('lost commit acknowledgement')
            return result
        with patch('tinytag.TinyTag.get',return_value=self.tag),patch.object(self.audit,'save',side_effect=lost):
            with self.assertRaises(sqlite3.OperationalError):self.audit.step()
        self.assertEqual(self.row()['state'],'verified')
        self.assertFalse(self.audit.step())
        self.assertEqual(self.row()['year'],1985)
        with contextlib.closing(self.m.connect()) as db:
            self.assertEqual(db.execute('SELECT count(*) FROM metadata_audit').fetchone()[0],1)

    def test_sqlite_failure_before_commit_leaves_retryable_work(self):
        self.audit.seed()
        original=self.audit.save
        def unavailable(item,**kwargs):
            if item['state']=='verified':raise sqlite3.OperationalError('database busy')
            return original(item,**kwargs)
        with patch('tinytag.TinyTag.get',return_value=self.tag),patch.object(self.audit,'save',side_effect=unavailable):
            with self.assertRaises(sqlite3.OperationalError):self.audit.step()
        self.assertEqual(self.row()['state'],'researching')
        self.assertFalse(self.audit.step())
        self.assertEqual(self.row()['state'],'failed')

    def test_corrupt_provider_cache_is_refetched_in_background(self):
        self.m.lookup(self.track,self.tag,date_only=True)
        with contextlib.closing(self.m.connect()) as db:
            db.execute("UPDATE metadata_fetch_cache SET payload='invalid json'");db.commit()
        before=len(self.calls)
        result,_=self.m.lookup(self.track,self.tag,date_only=True)
        self.assertEqual(result['values']['year'],1985)
        self.assertGreater(len(self.calls),before)

    def test_newer_lookup_does_not_reuse_expired_cached_results(self):
        self.m.lookup(self.track,self.tag,date_only=True)
        before=len(self.calls)
        with contextlib.closing(self.m.connect()) as db:
            db.execute('UPDATE metadata_fetch_cache SET checked=0');db.commit()
        self.record['first-release-date']='1984'
        result,_=self.m.lookup(self.track,self.tag,date_only=True)
        self.assertEqual(result['values']['year'],1984)
        self.assertGreater(len(self.calls),before)

    def prepare_report_databases(self):
        with sqlite3.connect(Path(self.temp.name)/'catalog.db') as db:
            db.executescript('CREATE TABLE tracks(id,title,artist,album,modified_ns,available); CREATE TABLE track_metadata(track_id,year);')
            db.execute('INSERT INTO tracks VALUES(?,?,?,?,?,1)',(1,'Song','Artist','Greatest Hits',self.modified))
            db.execute("INSERT INTO track_metadata VALUES(1,'2001')")
        with sqlite3.connect(Path(self.temp.name)/'browse.sqlite3') as db:
            db.execute('CREATE TABLE browse_tags(id,modified,payload)')
            db.execute('INSERT INTO browse_tags VALUES(?,?,?)',(1,self.modified,json.dumps({'year':2001,'date_source':'release-tag'})))

    def test_report_is_read_only_and_retains_edition_and_recording_provenance(self):
        from tools.audit_recording_dates import audit
        self.prepare_report_databases();self.run_audit()
        details=Path(self.temp.name)/'audit.jsonl'
        result=audit(Path(self.temp.name),details)
        self.assertEqual(result['database_writes'],0)
        self.assertEqual(result['verified_changes']['added_original_year'],1)
        row=json.loads(details.read_text())
        self.assertEqual(row['edition_year'],2001)
        self.assertEqual(row['verified_recording_year'],1985)
        self.assertEqual(details.stat().st_mode & 0o777,0o600)

    def test_prioritization_changes_only_pending_queue_order_not_dates_or_finished_work(self):
        from tools.audit_recording_dates import prioritize
        self.audit.seed()
        self.assertEqual(prioritize(Path(self.temp.name),[1]),[1])
        self.assertEqual(self.row()['priority'],0)
        self.assertNotIn('year',self.row())
        self.run_audit()
        self.assertEqual(prioritize(Path(self.temp.name),[1]),[])
        self.assertEqual(self.row()['year'],1985)
