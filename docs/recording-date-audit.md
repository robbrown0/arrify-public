# Recording release-date audit

The music-title year means the first release of the particular recording being
played. It is separate from the release date of the album edition containing it.
For example, a 2001 compilation can contain a recording first released in 1985.

This follows MusicBrainz's distinction between [recordings](https://musicbrainz.org/doc/Recording)
and [release dates](https://musicbrainz.org/doc/Style/Release#Date), and Picard's
distinction between [release-group original dates and recording first-release dates](https://picard-docs.musicbrainz.org/en/v3.0/variables/tags_basic.html).
An `originaldate` file tag can describe the original album release, so its label
alone does not establish a particular recording's earliest release.

[Recording style guidance](https://musicbrainz.org/doc/Style/Recording) treats
mastering changes as the same recording, while different performances, remixes
and structural edits can be different recordings. The audit preserves those
distinctions. It does not substitute a composition's age or a live performance
date for its recording's first release. It also does not derive a release year
from an ISRC's year element: [IFPI identifies that as the code-assignment year](https://isrc.ifpi.org/isrc-standard/isrc-structure).

## Verification and storage

The existing metadata worker performs the audit off the playback path. It checks
artist/title identity, performance and mix qualifiers, available album context,
duration, and embedded or previously strongly verified recording identifiers.
It then uses the recording's `first-release-date`, validating the date and year.
Incomplete or ambiguous results are retained for review rather than converted
to an album-date guess. Conflicts with manually verified sources remain flagged
without replacing the existing manual date.

`recording_date_audit` in the existing metadata database stores the exact file
revision and derived identity, provider recording ID and URL, date, confidence,
identity evidence, state and retry history. Verified corrections also receive
an entry in the existing metadata audit log. This adds a table; it does not
rewrite catalog titles, embedded tags, files, paths, favorites or playlists.
Older code ignores the additional table on rollback.

Library publication verifies the same file revision and identity before using
the audited date. The track's optional `release_year` continues to work with
build 89 and existing Sonos/Alexa/web presentation. The edition year is retained
separately, and album metadata uses that edition date. An ambiguous audited
recording date is withheld from title presentation. Transient provider failures
do not turn into a guessed correction.

## Background operation

The audit shares the current metadata provider and its request limiter. Public
MusicBrainz results are cached with a 5,000-entry/32-MiB bound; search results
expire after a day and entity lookups after 30 days. No request-time external
lookup, audio upload, or fingerprint submission is introduced.

Work persists across restarts. The normal research queue now chooses the oldest
pending work, preventing retried low-numbered tracks from starving older work.
The date audit and normal research receive alternating turns. Each date job has
bounded retries with backoff; exhausted errors remain visible. Verified dates
are rechecked after 90 days, unresolved reviews after 30 days, and exhausted
errors after seven days. File or identity changes invalidate old audit evidence.

The existing administrator metadata response includes date-audit counts. For a
private per-track audit and optional queue prioritization, use:

```sh
python3 tools/audit_recording_dates.py --data /path/to/arrify-data \
  --report /private/audit-summary.json --details /private/audit-details.jsonl
python3 tools/audit_recording_dates.py --data /path/to/arrify-data \
  --report /private/audit-summary.json --prioritize 42
```

The default command is read-only with respect to the library databases and does
not access media. `--prioritize` changes only pending audit priorities, under an
SQLite writer lock and payload revision check. Reports are private local files.
Their SQL-row scope can include rows excluded from the published library; the
background worker seeds the actual published music snapshot.

Deploy the backend after normal server validation, preserving production code
overlays and runtime dependencies. Follow `RELEASE-BASELINE.md` for consistent
backups, playback-aware recreation, health verification and rollback. A new
TestFlight build is unnecessary for this backend-only correction; normal
metadata refresh supplies the already-supported `release_year` field. Previously
cached native metadata may require its normal refresh or a new playback request.
