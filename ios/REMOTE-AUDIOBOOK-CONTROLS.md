# Remote audiobook owner adapter

Audiobooks use their existing lease, book ID, native-session anchor, music owner
epoch, and music intent fences. They do not use the music queue revision as an
audiobook command identity. Remote attributes expose a SHA-256 digest of the
random lease, never the media lease or a streaming URL.

Only the authenticated native family that owns a valid online book lease can
publish controls or receive commands. The owner reuses its existing heartbeat to
start one bounded 15-second long poll. The server wakes it for a command. No timer,
audio session, silent audio, or background assertion keeps a controller or paused
owner running. An owner sample expires after 35 seconds; a paused owner suspended
by iOS may need to reopen Arrify before remote resume is available. A stale book
session is never represented as the previous music queue.

The remote extension's scoped grant and fresh one-use LAN proof authorize enqueue
and each receipt read. The mailbox permits one pending command per account,
expires commands after eight seconds, and retains at most 16 receipts for up to
68 seconds. Controller family, account, grant, and anchor revocation are checked again at
delivery and at a one-shot owner claim immediately before execution. Delivery
and claim are at most once. A lost delivery, claim response, or ACK is an uncertain
result, not permission to retry or claim success. All mailbox state is memory-only.
Restarting the server does not replay commands.

Immediately before execution the owner checks current server audiobook ownership,
its local account/generation/book/lease, the command's session/epoch, and expiry.
It delegates to the existing `AudiobookStore.remote` methods. Scoped remote resume
also fences the existing resume method's final state read: an ownership change or
network failure cannot trigger local takeover or offline fallback. Default local
resume behavior remains unchanged. The adapter does not
write listening checkpoints, alter queues, seize ownership, change offline
recovery, or replace playback/skip implementation. Configured back/forward
intervals are supplied by the owner and executed by the existing methods. Rate
changes use the existing preferences method. Progress projects at the owner's
confirmed rate, bounded by duration.

Success requires an owner ACK after the existing operation settles. Authentication,
owner changes, expiry, lost replies, and operations that do not settle in the
bounded confirmation window are not reported as successful playback. Snapshot
and command APIs contain media metadata for presentation, but no new diagnostic
uploads or raw command logging are introduced. Artwork reuses the authenticated
owner's existing cache and is downsampled once per loaded cover, to at most 1,400
JPEG bytes. The server admits at most 96×96 decoded dimensions, with a safe
placeholder for invalid/missing data. No public media URL or large APNs image is
introduced. Owner records are capped at 256; command receipts at 4,096 globally.

Physical acceptance remains required: streamed and downloaded online books,
offline downloaded books, lock/suspension while playing and paused, network
departure/return, switching books/music/devices, configured skip intervals,
playback rates, and dropped/late command or ACK responses. Simulator tests cannot
establish paused-owner background availability. Older-OS presentation is handled
by the separate Live Activity adapter; both paths use the same scoped authorization.

Deployment is additive: load `remote_audiobooks.py`, update `audiobooks_http.py`
and server wiring alongside the remote-media migration. No audiobook database
migration is needed. Roll back to the prior immutable server image and prior app
build through the established release worker; in-memory commands are discarded.
