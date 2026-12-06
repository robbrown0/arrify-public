"""Reuse the existing private player's embedded-tag index, read-only.
No player settings, files, or databases are modified. Normal file stat validation
still runs before cached metadata is used. Newly changed files are parsed directly.
"""
import json
import os
import sqlite3
from pathlib import Path
from .store import now

def seed(store,path,source_map):
    if not path: return 0
    conn=sqlite3.connect(Path(path).resolve().as_uri()+'?mode=ro',uri=True)
    count=0; pending=[]; roots={}
    # A normal stat/tag scan validates these entries below. Re-seeding one
    # cannot improve it, and even INSERT OR IGNORE acquires SQLite's writer
    # lock. Avoid both that write and repeated NAS realpath walks.
    known={r[0] for r in store.db.execute('SELECT path FROM files')}
    def flush():
        nonlocal count
        if pending:
            with store.db:
                cur=store.db.executemany('INSERT OR IGNORE INTO files VALUES(?,?,?,?,?)',pending)
            count+=cur.rowcount; pending.clear()
    try:
        for r in conn.execute('''SELECT t.source,t.relative_path,t.size,t.modified_ns,m.title,m.artist,m.album,m.year,m.confidence
             FROM tracks t JOIN track_metadata m ON m.track_id=t.id
             WHERE t.available=1 AND m.file_modified_ns=t.modified_ns AND m.title<>'' AND m.artist<>'' '''):
            source,relative,size,modified,title,artist,album,year,confidence=r
            if source not in source_map: continue
            if source not in roots:roots[source]=Path(source_map[source]).resolve()
            root=roots[source]
            # This is only an early skip, never the validation of a new path.
            # New paths still resolve symlinks and must remain inside the root.
            if os.path.abspath(root/relative) in known:continue
            target=(root/relative).resolve()
            if not target.is_relative_to(root): continue
            if str(target) in known:continue
            payload={'artist':artist,'title':title,'album':album,'date':year,'recording_ids':[],'isrcs':[],
                     'album_ids':[],'genres':[],'path':str(target),'owned':True,'metadata_origin':'existing-embedded-tag-index','confidence':confidence}
            pending.append((str(target),size,modified,json.dumps(payload),now()))
            known.add(str(target))
            if len(pending)>=250:flush()
        flush()
    finally: conn.close()
    return count
