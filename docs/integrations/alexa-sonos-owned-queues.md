# Alexa audio on locally owned Sonos queues

`"sonos_owned_queues": true` is a separate, experimental administrator opt-in in
the private Alexa configuration. It implies Sonos coordinator discovery and
uses the existing HTTPS custom skill. A reachable household discovery seed may
still be necessary when container networking blocks multicast. The option is
off by default and has not passed actual spoken-path acceptance.

This path is generic across the discovered coordinators on the operator's LAN.
Room names are display labels. A verified coordinator UUID, linked account,
Alexa device, queue generation and owner context determine ownership. Neither
an address nor a discovery result authorizes playback. Internet-hosted operators
without access to their user's Sonos LAN need the native provider integration.

## Handoff and metadata

A fresh, authenticated Alexa-origin current item must be observed on exactly one
coordinator. Playing-source adoption requires a recent real Play, Resume or Started
transition. A paused current source requires recent authenticated Play/Pause
evidence or a fresh explicit authenticated Resume. Startup polling cannot adopt
historical paused sources merely because their legacy URL remains valid. A
paused migration itself sends no Play; an explicit Resume sends Play only after
the new owned queue and source are proved.
An intervening Pause or Stop intent vetoes playing-source adoption until actual
paused state or a later authenticated start is observed.
The receiver-advertised QueuePolicy field is a string; allocation uses its empty
default. A queue-only receiver probe rejected the string `"0"` with UPnP 402.
The fresh authenticated legacy source authorizes the first nonzero queue.
The controller confirms its contents and checks spare viability without writes,
then selects and verifies that exact populated queue while STOPPED. Only then
may a durable single-use permission create the initial spare. That permission
binds the authenticated intent, runtime, family/device/coordinator, logical
queue, epoch and selected source/owner/content/update proof. Receiver tests
found both empty and populated unselected queues absent after another Create;
populating an unselected queue alone does not preserve it. Later selections
reuse the two verified slots and cannot use this initial-allocation permission.
The prepared slot contains the current occurrence and one upcoming item with title, artist, album, artwork
and parser-confirmed duration, selects the queue and preserves the observed
offset. Account and exact source checks repeat after metadata work and directly
before writes. Missing duration is omitted; no duration is guessed.

The default Sonos queue, group membership and volume are untouched. The previous
next-URI continuity option and ordinary Echo behavior keep their existing rules
when this option is disabled. A new local queue does not establish a registered
Sonos provider badge or native Alexa Music catalog availability.

## Ownership, media and recovery

SQLite stores the logical occurrence IDs, coordinator/device/epoch binding,
native queue ID, opaque owner context, retained physical entries, request IDs
and bounded interrupted-write journal. Queue edits, a different current source,
an invalid account, a different owner or ambiguous destination cancel or suspend
control. Expired discovery suspends controls until fresh topology returns.

Each family/device/coordinator has two persistent physical slots with separate
opaque owner/context markers. A new logical epoch reserves the inactive slot.
Its previous contents are cleared only after owner, exact URI digests, UpdateID
and the unchanged selected source are proved. Digests and interrupted writes
remain available after retired logical queues are removed. Late writes and old
media links fail the logical reservation check even when a physical slot is reused.
A missing CreateQueue reply is reconciled through AttachQueue; it never triggers
a second Create attempt for the same slot. Same-owner Create is not reuse: the
receiver probe allocated another ID. Known-owner Attach preserved ID and context.

Slot ledgers live for the linked family's lifetime. Relinking into a new family can
allocate another pair. The advertised service has no physical queue-destroy
operation, so backend family revocation cancels grants and ledger access while
the device may retain its old allocations. Missing physical owners or changed
slot contents suspend reuse. A known-empty, unreserved handle may be replaced
only after both exact owner lookup (718) and exact queue lookup (701) return
validated missing-object SOAP faults, and a fresh authenticated direct-source
selection authorizes that replacement. A timeout or unusable response never
authorizes another allocation. The durable audit counts all historical attempts
and retired IDs honestly; replacement keeps at most two live handles, rather
than claiming that the lifetime allocation count remains two. A second narrow
rule permits a populated handle only when a detached preparation is durably
audited as never selected, with its original source proof, hashes, owner/context
and generation retained before a fresh Play replaces that preparation. The same
two missing-object faults and fresh initial allocation permission are required.
An unavailable abort audit cannot block ordinary Basic playback or license a
replacement. Arbitrary populated or previously selected missing handles remain
unrepairable through this rule. Each family/device/coordinator ledger permits
at most four historical allocation attempts and two live handles.

The separate `alexa-sonos` media scope uses opaque, digest-only stored grants.
The URI remains stable through authenticated renewal. New fetches require an
unexpired media grant and a fresh, exact physical ownership lease. Active
transfers recheck revocation, generation, occurrence and lease validity. Neither
downloads nor prefetch advance listening state or extend the ownership lease.
The controller can renew an expired paused session only after proving the same
native queue URI, retained items, update ID and owner context. Recovery itself
never sends Play. An interrupted initial offset seek is completed only by an
explicit authenticated Resume.

Intent is persisted before network writes. A missing AddURI or prune reply is
reconciled from its exact before/after occurrence lists and one update-ID
transition. Unknown edits are fenced; writes are never blindly replayed. The
acknowledged update is saved atomically with physical confirmation, preserving
that exact result through a crash before logical completion. The first track
in a new native queue is the actual selected occurrence, so a crash
cannot leave a Previous item selected. Duplicate request IDs cannot skip twice
after a missing Seek or Play reply. Late AudioPlayer lifecycle events are
discarded before legacy state or its request cache can change an owned route.
Initial legacy request IDs are fenced before the first staging write, including
when the source switch's acknowledgement is lost.
After a definitively failed handoff that never selected an owned source, ordinary
Basic lifecycle callbacks keep their normal family/current/queued-token checks
and continuation behavior. Selected epochs and previous owned snapshots retain
the strict late-callback fence.

Preparation yields between durable phases within three-second coordinator turns.
The same logical generation can reconcile a bounded timeout without allocating
another family or retrying CreateQueue. Pause and Stop revoke the unfinished
setup's permission while retaining its checkpoint for a fresh authenticated
Resume; spent permission never becomes unspent. An app-side physical pause is
never undone by the pending automatic Play. After a process restart, a queue can
be read and renewed, but creation, offset seeking and playback require a new
authenticated continuation. An expired intent likewise cannot seek or play.
Explicit selections report pending until actual receiver confirmation; retries
of the same request ID cannot create another generation.

During a replacement, one bounded previous-generation snapshot retains the
currently playing source's existing media binding and physical lease. Only
fresh source/owner/content/update proof renews that lease. The previous scope is
revoked when source selection begins; ambiguous selection cannot restore it.
Cancellation before selection can restore the old generation only after exact
physical proof, allowing Pause and Resume to continue controlling its old track.
Different sources and revoked accounts cannot trigger that rollback.
The restored occurrence, state and offset come from current receiver readback;
rollback never seeks or plays. An observable physical Pause, retained-track
transition or position discontinuity cancels the replacement. Position tracking
tolerates four seconds of clock/receiver rounding, so smaller seeks cannot be
reliably distinguished from normal advancement. A detached generation remains
fenced even if its old physical queue later returns; only a fresh selection can
establish a new epoch.

The physical queue retains up to eight Previous items, current and one upcoming
item. Channels retain bounded logical history. Actual PLAYING observations count
each occurrence once; the already-counted initial Alexa occurrence is preserved.
Next, Previous, pause, stop, resume, start over, shuffle and loop use authenticated
source checks. Finite exhaustion never automatically restarts. Disabling loop at
a cycle boundary removes an unstarted repeat item. A different source keeps the
old session fenced until an explicit new selection releases it.

Each coordinator has its own control lock. Four workers poll independently with
absolute operation deadlines; an unreachable room cannot hold the global voice
control lock. Exported playback observations come only from recent physical
state, and omit URLs, grants, owner IDs and raw Alexa device IDs.

## Acceptance still required

Unit and local fake-HTTP tests cover metadata, continuity, signed media, bounded
windows, paused restart, revocation, generation/source changes and missing-write
recovery, including more than one hundred selections across a restart with two
physical allocations. Before enabling a deployment, qualify a real spoken invocation or
configured Alexa routine, then confirm the first track's title/artwork/timeline,
several transitions, native app pause/resume and Previous/Next, a long pause and
process restart, source takeover and group/coordinator changes. Preserve the
operator's normal queue and control only the expressly authorized test room.
Physical Attach/clear/refill behavior with an owned queue selected still requires
that qualification. An earlier queue-only probe observed an unexplained source
transition after allocation and stopped without restoring or selecting a source.

The earlier bounded Office experiment demonstrated rich Sonos UI from an owned
nonzero queue holding actual Alexa-origin audio. That experiment does not
qualify this implementation, Alexa Music publishing or provider attribution.
