#!/usr/bin/env python3
"""Audit cached dates without media access; optionally prioritize queued IDs."""
import argparse
import collections
import datetime
import json
import os
from pathlib import Path
import sqlite3
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app.release_year import _year


def read_database(directory, name):
    db = sqlite3.connect((directory/name).resolve().as_uri()+'?mode=ro', uri=True, timeout=5)
    db.row_factory = sqlite3.Row
    return db


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(path, os.O_WRONLY|os.O_CREAT|os.O_TRUNC|os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'w') as stream:
        json.dump(value, stream, indent=2);stream.write('\n')


def audit(directory, details=None):
    catalog = read_database(directory, 'catalog.db')
    metadata = read_database(directory, 'metadata.sqlite3')
    browse = read_database(directory, 'browse.sqlite3')
    try:
        research = {r['id']:json.loads(r['payload']) for r in metadata.execute('SELECT id,payload FROM research')}
        overrides = {r['id']:json.loads(r['payload']) for r in metadata.execute('SELECT id,payload FROM overrides')}
        tags = {r['id']:(r['modified'],json.loads(r['payload'])) for r in browse.execute('SELECT * FROM browse_tags')}
        has_audit = metadata.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='recording_date_audit'").fetchone()
        checked = {r['id']:json.loads(r['payload']) for r in metadata.execute('SELECT id,payload FROM recording_date_audit')} if has_audit else {}
        provenance = collections.Counter();states = collections.Counter();changes = collections.Counter();count = 0
        stream = None
        if details:
            details.parent.mkdir(parents=True, exist_ok=True)
            stream = os.fdopen(os.open(details, os.O_WRONLY|os.O_CREAT|os.O_TRUNC|os.O_NOFOLLOW, 0o600), 'w')
        try:
            for row in catalog.execute('SELECT t.id,t.title,t.artist,t.album,t.modified_ns,m.year FROM tracks t LEFT JOIN track_metadata m ON m.track_id=t.id WHERE t.available=1 ORDER BY t.id'):
                tid = row['id'];modified = row['modified_ns'];count += 1
                tag_modified, tag = tags.get(tid, (None, {}))
                if tag_modified != modified: tag = {}
                override = overrides.get(tid, {})
                if override.get('modified') != modified: override = {}
                job = research.get(tid, {})
                if job.get('modified') != modified: job = {}
                result = checked.get(tid, {})
                if result.get('modified') != modified: result = {}
                source = 'existing-researched-year' if _year(override.get('values', {}).get('year')) else (
                    'embedded-original-unverified' if tag.get('date_source') == 'original' and _year(tag.get('year')) else
                    'edition-only' if _year(row['year']) or _year(tag.get('year')) else 'missing')
                provenance[source] += 1;states[result.get('state', 'not-started')] += 1
                before = result.get('before', {}).get('display_year')
                if result.get('state')=='verified':
                    changes['added_original_year' if before is None else 'confirmed_original_year' if before==result.get('year') else 'corrected_original_year'] += 1
                elif result.get('state')=='review' and result.get('withhold') and before:
                    changes['withheld_ambiguous_year'] += 1
                if stream:
                    stream.write(json.dumps(dict(id=tid,title=row['title'],artist=row['artist'],album=row['album'],
                        edition_year=_year(row['year']),original_tag_year=_year(tag.get('year')) if tag.get('date_source')=='original' else None,
                        researched_year=_year(override.get('values',{}).get('year')),source=override.get('source'),
                        provenance=source,research_state=job.get('state','not-started'),
                        audit_state=result.get('state','not-started'),verified_recording_year=result.get('year'),
                        before_display_year=before,recording_source=result.get('source'),
                        proposed_year=_year(result.get('proposal',{}).get('original_release_date')),reason=result.get('reason')), ensure_ascii=False)+'\n')
        finally:
            if stream: stream.close()
        assert catalog.total_changes == metadata.total_changes == browse.total_changes == 0
        return dict(observed_utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                    scope='Available SQL music rows; published library exclusions are applied by the background audit.',
                    available_music_rows=count,provenance=dict(provenance),date_audit_states=dict(states),verified_changes=dict(changes),
                    research_states=dict(collections.Counter(j.get('state') for j in research.values())),
                    database_writes=0,media_files_accessed=False)
    finally:
        catalog.close();metadata.close();browse.close()


def prioritize(directory, ids):
    # Changes queue priority only, using an optimistic payload revision under
    # SQLite's writer lock. It cannot apply dates or replay finished work.
    with sqlite3.connect(directory/'metadata.sqlite3', timeout=5) as db:
        db.execute('BEGIN IMMEDIATE');changed = []
        for tid in ids:
            row = db.execute("SELECT payload FROM recording_date_audit WHERE id=? AND state IN ('pending','failed')", (tid,)).fetchone()
            if not row: continue
            value = json.loads(row[0]);value['priority'] = 0
            cursor = db.execute('UPDATE recording_date_audit SET priority=0,payload=? WHERE id=? AND payload=?', (json.dumps(value),tid,row[0]))
            if cursor.rowcount: changed.append(tid)
        return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--details', type=Path)
    parser.add_argument('--prioritize', type=int, nargs='+', default=[])
    args = parser.parse_args()
    if args.report.suffix.lower()!='.json' or args.details and args.details.suffix.lower()!='.jsonl':
        parser.error('Use .json for the summary and .jsonl for private per-track details; database/media paths are not outputs.')
    protected={(args.data/name).resolve() for name in ('catalog.db','metadata.sqlite3','browse.sqlite3')}
    if args.report.resolve() in protected or args.details and args.details.resolve() in protected:
        parser.error('Audit output cannot replace a library database.')
    changed = prioritize(args.data, args.prioritize) if args.prioritize else []
    result = audit(args.data, args.details)
    result['prioritized_ids'] = changed
    if changed: result['database_writes'] = len(changed)
    write_json(args.report, result)
    print(json.dumps(result, indent=2))


if __name__ == '__main__': main()
