"""Background, recording-specific date audit; never write media or catalog tags."""
import collections
import contextlib
import hashlib
import json
import math
import os
import re
import sqlite3
import time
import threading
import urllib.parse

from .release_year import _year

POLICY = 1
MBID = re.compile(r'[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}')
SUSPECT = re.compile(r'\b(best of|greatest|compilation|anthology|collection|remaster|deluxe|anniversary)\b', re.I)


def identity(track):
    return hashlib.sha256(json.dumps([track.get(k, '') for k in ('artist', 'title', 'album')], ensure_ascii=False).encode()).hexdigest()


def variants(title, *, album='', comment=''):
    # Words in the composition's title (e.g. "Live and Let Die") are not
    # performance markers. Inspect qualifiers and explicit album context.
    qualifiers = re.findall(r'[\[(]([^\])]+)[\])]', str(title))
    qualifiers += re.findall(r'\s[-–—]\s(.+)$', str(title))
    text = ' '.join([*qualifiers, str(comment)]).casefold()
    flags = set(re.findall(r'\b(live|remix|acoustic|instrumental|karaoke|demo|mono|stereo)\b', text))
    if re.search(r'\bre[ -]?record(?:ed|ing)?\b', text): flags.add('rerecorded')
    if re.search(r'\b(?:radio|single|extended)\s+(?:edit|mix|version)\b|\bedit(?:ed)?\b', text): flags.add('edit')
    if re.search(r'\bunplugged\b', text): flags.update(('live', 'acoustic'))
    album = str(album).casefold()
    if re.search(r'\blive (?:at|in|from)\b|\bin concert\b', album) or album.strip() == 'live': flags.add('live')
    if 'unplugged' in album: flags.update(('live', 'acoustic'))
    if re.search(r'\bre[ -]?record(?:ed|ing)?\b', album): flags.add('rerecorded')
    return flags


def matches(track, recording):
    from .radio import artist_key
    credit = ''.join(str(v.get('name', v.get('artist', {}).get('name', ''))) + v.get('joinphrase', '')
                     for v in recording.get('artist-credit', []) if isinstance(v, dict)).strip()
    return (not recording.get('video', False)
            and artist_key(track.get('artist', '')) == artist_key(credit)
            and title_key(track.get('title', '')) == title_key(recording.get('title', ''))
            and variants(track.get('title', ''), album=track.get('album', ''))
            == variants(recording.get('title', ''), comment=recording.get('disambiguation', '')))


def title_key(title):
    from .search import normalize
    return normalize(search_title(title))


def search_title(title):
    """Preserve punctuation for provider search; normalize only for comparison."""
    def qualifier(value):
        return bool(variants('', comment=value) or re.search(r'\bremaster(?:ed|ing)?\b', value, re.I))
    title = re.sub(r'[\[(]([^\])]+)[\])]', lambda m: '' if qualifier(m[1]) else m[0], str(title))
    title = re.sub(r'\s[-–—]\s(.+)$', lambda m: '' if qualifier(m[1]) else m[0], title)
    return title.strip()


def recording_hint(value):
    parsed = urllib.parse.urlsplit(str(value or ''))
    match = re.fullmatch(r'/recording/(' + MBID.pattern + r')/?', parsed.path)
    return match[1] if parsed.scheme == 'https' and parsed.netloc == 'musicbrainz.org' and not parsed.query and match else None


def project(track, audit, modified):
    """Attach checked dates only to the unchanged derived recording identity."""
    if not audit or audit.get('policy') != POLICY or audit.get('modified') != modified or audit.get('identity') != identity(track): return
    if audit.get('state') == 'verified':
        year = _year(audit.get('original_release_date'))
        if (year and year == audit.get('year') and audit.get('confidence', 0) >= 95
                and recording_hint(audit.get('source')) == audit.get('recording_id')):
            track.update(recording_release_date=audit['original_release_date'], recording_date_source='recording-audit',
                         recording_date_url=audit['source'])
    elif audit.get('state') == 'review' and audit.get('withhold'):
        track['recording_date_withheld'] = True


class RecordingDateAudit:
    """Persistent work, driven by the existing metadata worker/provider limiter."""
    def __init__(self, metadata):
        self.metadata = metadata
        self.results = {}
        self.known = {}
        self.turn = 0
        self.seed_lock = threading.Lock()
        self.inflight = None
        self.recover_pending = None
        with contextlib.closing(metadata.connect()) as db:
            db.execute('''CREATE TABLE IF NOT EXISTS recording_date_audit(
                id INTEGER PRIMARY KEY, modified INTEGER NOT NULL, identity TEXT NOT NULL,
                priority INTEGER NOT NULL, state TEXT NOT NULL, queued REAL NOT NULL,
                next_attempt REAL NOT NULL, payload TEXT NOT NULL)''')
            db.execute('CREATE INDEX IF NOT EXISTS recording_date_audit_queue ON recording_date_audit(state,priority,queued)')
            for tid, raw in db.execute('SELECT id,payload FROM recording_date_audit'):
                item = json.loads(raw)
                if item['state'] == 'researching':
                    item['state'] = 'pending'
                    db.execute("UPDATE recording_date_audit SET state='pending',payload=? WHERE id=?", (json.dumps(item), tid))
                self.known[tid] = (item['modified'], item['identity'], item.get('policy'), self.refresh_after(item))
                if item['state'] in ('verified', 'review'): self.results[tid] = item
                elif item.get('retained_verified'): self.results[tid] = item['retained_verified']
            db.commit()

    def snapshot(self):
        with self.metadata.lock: return dict(self.results)

    @staticmethod
    def refresh_after(item):
        days = {'verified':90, 'review':30, 'error':7}.get(item['state'])
        return item.get('updated', 0)+days*86400 if days else math.inf

    def seed(self, *, tracks=None, current=None, tags=None):
        if not self.seed_lock.acquire(blocking=False): return 0
        try: return self._seed(tracks=tracks, current=current, tags=tags)
        finally: self.seed_lock.release()

    def _seed(self, *, tracks=None, current=None, tags=None):
        lib = self.metadata.lib
        if tracks is None:
            with lib.index_lock: tracks = dict(getattr(lib, 'tracks', {}))
        if current is None: current = self.metadata.current_files()
        if tags is None:
            with lib.discovery.lock: tags = dict(lib.discovery.tags)
        now = time.time()
        rows = []
        for tid, track in tracks.items():
            modified = current.get(tid)
            if modified is None: continue
            signature = (modified, identity(track), POLICY)
            known = self.known.get(tid)
            if known and known[:3] == signature and now < known[3]: continue
            item = dict(id=tid, modified=modified, identity=signature[1], policy=POLICY,
                        priority=1 if SUSPECT.search(track.get('album', '')) else 2,
                        state='pending', queued=now, updated=now, next_attempt=0, attempts=0)
            tag_modified, tag = tags.get(tid, (None, {}))
            if tag_modified != modified: tag = {}
            item['before'] = dict(display_year=_year(track.get('release_year')), edition_year=_year(track.get('edition_year')),
                                  researched_year=_year(track.get('catalog_year')), source=track.get('recording_date_manual_source',track.get('catalog_metadata_source')),
                                  embedded_date_source=tag.get('date_source'), embedded_year=_year(tag.get('year')))
            old = self.results.get(tid, {})
            if (old.get('state') == 'verified' and old.get('modified') == modified
                    and old.get('identity') == signature[1] and recording_hint(old.get('source')) == old.get('recording_id')):
                item['prior_recording_id'] = old['recording_id']
                item['retained_verified'] = {k:v for k,v in old.items() if k not in ('before','retained_verified','attempt_errors')}
            rows.append(self.row(item))
        if rows:
            with contextlib.closing(self.metadata.connect()) as db:
                for offset in range(0, len(rows), 500):
                    with self.metadata.lock:
                        db.executemany('INSERT OR REPLACE INTO recording_date_audit VALUES(?,?,?,?,?,?,?,?)', rows[offset:offset+500])
                        db.commit()
                        for row in rows[offset:offset+500]:
                            self.known[row[0]] = (row[1], row[2], POLICY, math.inf)
                            retained = json.loads(row[7]).get('retained_verified')
                            if retained: self.results[row[0]] = retained
                            else: self.results.pop(row[0], None)
        return len(rows)

    @staticmethod
    def row(item):
        return (item['id'], item['modified'], item['identity'], item['priority'], item['state'],
                item['queued'], item.get('next_attempt', 0), json.dumps(item))

    def save(self, item, *, publish=False, evidence=None):
        item = {**item, 'updated': time.time()}
        with self.metadata.lock:
            before = self.results.get(item['id'])
            with contextlib.closing(self.metadata.connect()) as db:
                db.execute('BEGIN IMMEDIATE')
                current = db.execute('SELECT modified,identity FROM recording_date_audit WHERE id=?', (item['id'],)).fetchone()
                if current != (item['modified'], item['identity']): return None
                db.execute('INSERT OR REPLACE INTO recording_date_audit VALUES(?,?,?,?,?,?,?,?)', self.row(item))
                if evidence is not None:
                    db.execute('INSERT INTO metadata_audit(track_id,action,payload,created) VALUES(?,?,?,?)',
                               (item['id'], 'recording-date-audit', json.dumps({'before': before or item.get('before'), 'after': evidence}), int(item['updated'])))
                db.commit()
            if item['state'] in ('verified', 'review'): self.results[item['id']] = item
            elif item.get('retained_verified'): self.results[item['id']] = item['retained_verified']
            else: self.results.pop(item['id'], None)
            self.known[item['id']] = (item['modified'], item['identity'], item.get('policy'), self.refresh_after(item))
            if publish:
                self.metadata.changed = True
                self.metadata.generation += 1
        return item

    def step(self):
        if self.recover_pending:
            item = self.recover_pending
            with contextlib.closing(self.metadata.connect()) as db:
                row = db.execute('SELECT payload FROM recording_date_audit WHERE id=?', (item['id'],)).fetchone()
            current = json.loads(row[0]) if row else {}
            if current.get('state') == 'researching' and current.get('attempts') == item['attempts']:
                self.save(item)
            elif (current.get('state') in ('verified','review') and current.get('modified') == item['modified']
                  and current.get('identity') == item['identity']):
                # Reconcile a committed correction whose acknowledgement was
                # lost. Do not replace it with an error or append another audit.
                with self.metadata.lock:
                    self.results[item['id']] = current
                    self.metadata.changed = True
                    self.metadata.generation += 1
            self.recover_pending = None
        try:
            return self._step()
        except Exception:
            if self.inflight:
                item = self.inflight
                self.recover_pending = {**item, 'state':'error' if item['attempts']>=3 else 'failed',
                                        'reason':'Audit persistence failed; no date correction applied.',
                                        'next_attempt':time.time()+300}
            raise
        finally:
            self.inflight = None

    def _step(self):
        now = time.time()
        with contextlib.closing(self.metadata.connect()) as db:
            row = db.execute("SELECT payload FROM recording_date_audit WHERE state IN ('pending','failed') AND next_attempt<=? ORDER BY priority,queued,id LIMIT 1", (now,)).fetchone()
        if not row: return False
        item = json.loads(row[0])
        item.update(state='researching', attempts=item.get('attempts', 0)+1)
        self.inflight = dict(item)
        if self.save(item) is None: return True
        try:
            from tinytag import TinyTag
            lib = self.metadata.lib
            track = dict(lib.track(item['id']))
            row, filename = lib.music._track_file(item['id'])
            if row['modified_ns'] != item['modified'] or identity(track) != item['identity'] or os.stat(filename).st_mtime_ns != item['modified']:
                self.save({**item, 'state': 'stale', 'reason': 'Recording changed; it will be audited from a new snapshot.'})
                return True
            with self.metadata.lock:
                prior = self.metadata.jobs.get(item['id'], {})
                override = self.metadata.overrides.get(item['id'], {})
            if prior.get('modified') == item['modified'] and prior.get('state') == 'rejected':
                self.save({**item, 'state':'review', 'withhold':False,
                           'reason':'An existing manual metadata rejection is retained for review.'})
                return True
            hint = None
            if prior.get('modified') == item['modified']:
                proposed = prior.get('proposal', {})
                candidate = proposed.get('recording_id')
                if proposed.get('confidence', 0) >= 95 and recording_hint(proposed.get('url')) == candidate:
                    hint = candidate
            if not hint and override.get('modified') == item['modified'] and override.get('confidence', 0) >= 95:
                hint = recording_hint(override.get('year_source',override.get('source')))
            if not hint: hint = item.get('prior_recording_id')
            if not isinstance(hint, str) or not MBID.fullmatch(hint): hint = None
            tag = TinyTag.get(filename, duration=True, image=False)
            proposal, reason = self.metadata.lookup(track, tag, date_only=True, recording_hint=hint)
            if not proposal or not proposal.get('auto') or not _year(proposal.get('original_release_date')):
                # A provider outage is handled below. An identity/date ambiguity
                # cannot be converted to a guessed year by an album-date fallback.
                retain_manual = self.metadata.is_manual_year(item['id'])
                self.save({**item, 'state': 'review', 'reason': reason, 'withhold': not retain_manual}, publish=not retain_manual)
                return True
            if (os.stat(filename).st_mtime_ns != item['modified']
                    or identity(lib.track(item['id'])) != item['identity']
                    or lib.music._track_file(item['id'])[0]['modified_ns'] != item['modified']):
                self.save({**item, 'state': 'stale', 'reason': 'Recording changed during verification.'})
                return True
            year = _year(proposal['original_release_date'])
            with self.metadata.lock: override = dict(self.metadata.overrides.get(item['id'], {}))
            if (override.get('modified') == item['modified'] and self.metadata.is_manual_year(item['id'],override)
                    and _year(override.get('values', {}).get('year')) not in (None, year)):
                self.save({**item, 'state': 'review', 'reason': 'Recording date conflicts with an existing manually verified source.',
                           'withhold': False, 'proposal': proposal}, publish=False)
                return True
            proof = dict(year=year, original_release_date=proposal['original_release_date'],
                         source=proposal['url'], recording_id=proposal['recording_id'],
                         confidence=proposal['confidence'], identity_evidence=proposal['identity_evidence'])
            self.save({**item, **proof, 'state': 'verified', 'reason': 'Verified first release of this recording.'},
                      publish=True, evidence=proof)
        except sqlite3.Error:
            raise
        except Exception as error:
            final = item['attempts'] >= 3
            errors = [*item.get('attempt_errors', []), {'attempt':item['attempts'], 'error':type(error).__name__, 'at':time.time()}][-3:]
            self.save({**item, 'state': 'error' if final else 'failed', 'error': type(error).__name__,
                       'attempt_errors':errors,
                       'reason': 'Provider or media metadata unavailable; no date correction applied.',
                       'next_attempt': now + min(3600, 300 * 4**(item['attempts']-1))})
        return True

    def status(self):
        with contextlib.closing(self.metadata.connect()) as db:
            counts = dict(db.execute('SELECT state,count(*) FROM recording_date_audit GROUP BY state'))
        return {'policy': POLICY, 'counts': counts, 'total': sum(counts.values()),
                'remaining': sum(counts.get(s, 0) for s in ('pending', 'researching', 'failed'))}
