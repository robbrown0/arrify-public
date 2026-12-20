# Alexa audio on a locally owned Sonos queue

`"sonos_owned_queues": true` is an experimental administrator opt-in in private
Alexa configuration. It implies coordinator discovery and uses the existing
HTTPS custom skill. It is off by default. Neither this feature nor direct
receiver testing establishes a registered provider badge or spoken-path acceptance.

The controller uses coordinator UUID, linked family, Alexa device and logical
epoch, independently of room names. Discovery identifies a destination but
never authorizes a write. The operator needs access to the Sonos LAN.

## One physical handle

Each family/device/coordinator retains one nonzero private queue with opaque
owner/context markers. A new pool may spend one journaled Create only while a
fresh authenticated, signed legacy Alexa current item is proved on exactly one
coordinator. The first current item and one lookahead carry title, artist,
album, artwork and bounded parser-confirmed duration; unknown duration is omitted.
The initial handoff preserves the observed offset. Startup cannot adopt an old
paused source without fresh authenticated authorization.

No spare is created. Actual receiver captures found that a second Create removed
an earlier private queue, including a populated selected STOPPED queue. Same-owner
Create also allocated a new ID. Attach is the reuse operation. A known missing
handle never licenses another Create; missing acknowledgements are reconciled by
exact owner lookup and full Browse. A valid Create ACK is saved while still
unverified, before post-call source checks. Unknown ACKs remain unknown rather
than becoming permission to allocate again.

Legacy two-slot audit rows remain immutable evidence. The narrowly recognized
failed selected-first migration preserves its four historical attempts and
retired records. Fresh authenticated legacy-source proof, both exact missing
faults for the old selected handle, and exact empty/update1 owner/context proof
for the already-created survivor permit reuse of that survivor with zero new
Creates. The missing selected handle is recorded as LOST-SELECTED, never relabeled
an empty or unselected retirement. No counters, families or journals are reset.

The default queue0, group membership and volume are untouched. Family revocation
invalidates authority and grants; the advertised service has no physical destroy
operation. Relinking a new family can leave historical receiver objects behind.

## Fresh selections and interrupted rebuilding

A new explicit Play or an API Previous beyond retained physical history can
rebuild the same handle. The response remains pending until receiver readback
confirms the requested result. A bounded old snapshot retains the old media
scope through a guarded Stop. Source, owner, full URI hashes, UpdateID and actual
current occurrence are proved again while STOPPED.

Some receivers reset a private queue to its first retained item at zero seconds
when Stop succeeds. The preparation records a one-use Stop intent before any
possible transmission. Within that same fresh runtime, request and generation,
it accepts either the unchanged current item or exactly that first-item reset,
only with the unchanged source, owner, context, full contents and UpdateID.
The actual stopped item becomes the durable preparation proof; no seek restores
the earlier item. A lost reply, duplicate request, poll or restart cannot send
Stop again. Cancellation or expiry before clearing preserves only the actual
readback, including a confirmed stopped first item.

Before transmitting the first destructive RemoveTrackRange, one SQLite
transaction records an irreversible boundary and transfers the reservation to
the new logical epoch. This revokes the old epoch before the network write.
Clearing uses StartingIndex1 and the exact known item count. Full readback must
match the journal before Adds/select/position/Play can proceed. ReplaceAllTracks
is not used and a fault is never treated as proof that nothing changed.

Before the irreversible boundary, cancellation may restore only the actual
old occurrence, transport state and offset after complete fresh physical proof.
It never seeks, plays or restores a captured URI. After that boundary, the same
physical queue URI cannot justify old-epoch rollback, even if Remove never
arrived. Ambiguous writes leave the new setup stopped and unconfirmed. Restart,
expired intent, Pause or Stop cannot resume destructive work, Seek or Play;
a fresh explicit Resume and exact journal reconciliation are required.
Different sources, edits, owner changes and account revocation detach permanently.
A historical source returning does not release that fence.

All mutations are journaled before transmission with exact before/after contents
and update IDs. Acknowledged update values survive crashes. Lost replies are
read back before any subsequent write; no unknown Create is retried. Three-second
coordinator turns release locks between durable stages. Request IDs remain
idempotent across pending setup and missing replies.

## Playback, shuffle and finite end

The physical window retains up to eight Previous items, current and one committed
lookahead. Current, history and already-enqueued lookahead keep the same queue,
epoch, occurrence IDs and media URLs when shuffle or loop changes. Only the
uncommitted logical future changes. Product responses say that songs already
queued will play first; they do not claim immediate replacement of lookahead.
No active future-tail deletion compensates for a mode change.

Loop off fixes an ordinal horizon at acceptance: the later of the end of the
cycle already started and the last committed occurrence. If A,B repeats and B
has the next A committed, that A may play once and then the queue ends. It does
not authorize another whole cycle. If a repeat cycle had actually started at
acceptance, it can finish. Polling, duplicate requests and restart cannot extend
the horizon. Natural finite exhaustion never sends Play.

Head pruning uses Queue.RemoveTrackRange's 1-based indexing; Browse is 0-based.
Only a known consumed prefix strictly before the immediately re-read current is
removed. Exact source/owner/list/update proofs and the journal surround each
RPC. UpdateID does not atomically fence a concurrent physical Previous or Seek.
Immediate post-write readback detects current/source drift and detaches without
compensating clear, Seek or Play. API Previous beyond physical history is an
explicit interrupted rebuild; the Sonos app can navigate only retained receiver
history. Actual PLAYING observations count each occurrence once.

## Media and qualification

Transport completion has a separate durable command intent, independent of the
queue-mutation journal. It binds the request hash, action, desired state, exact
queue/epoch/occurrence, source and owner/content proof to a fixed 30-second deadline.
Its one-use transmission marker commits before the receiver RPC. A missing reply
or TRANSITIONING state remains pending; duplicates, polling and restart only
observe the receiver and never retransmit Play or Seek. Exact desired-state proof
completes the same request. Timeout, cancellation and ownership/current drift
return an unconfirmed result without compensation. A fresh Pause, Stop or other
command cancels the older intent before its new receiver guards run.

Final preparation Play uses the same one-use engine. Internally observed PLAYING
does not publish success until setup_complete, the completed request and removal
of the preparation checkpoint commit atomically. A paused or cancelled setup
cannot resurrect a previously observed goal.

Transport result tombstones survive logical queue replacement, cache eviction
and Basic fallback. Known hashes are checked across the family before routing,
so losing or reassigning a renderer alias cannot grant a replay new authority.
Cached IDs from older versions are imported as inert terminal results: known
mode acknowledgements retain their duplicate response, while other cached IDs
become denials, without AudioPlayer directives or media URLs. This includes accepted
already-satisfied Pause/Stop/Resume requests. A historical request cannot start
a new paused generation. The family retains at most 8192 command records; new
transmissions are refused when full rather than evicting old replay fences.
Family revocation cascades those records. Media requests cannot settle commands
or extend their deadlines.

The separate `alexa-sonos` media scope uses opaque digest-only stored grants.
Unexpired grants also need a recent exact physical ownership lease. Fetches and
prefetches neither renew the lease nor count listening history. Trusted readback
can identify retained expired links; it cannot authorize public fetching. An
expired paused session can renew only after the exact source/owner/list/update
is proved. Recovery itself never sends Play.

Selected epochs fence late AudioPlayer events before legacy state/cache changes.
A failed handoff that never selected an owned source may continue ordinary Basic
callbacks through their unchanged family/current/queued-token checks.

Fake LAN and authenticated HTTP tests cover destructive second-Create behavior,
more than100 selections on one handle, historical migration with no allocation,
source/edit/revoke fences, media retention/revocation at the destructive boundary,
restart/cancel/lost ACKs, paused mode changes and exact finite horizons. Direct
Office qualification must still prove rich first-track UI, natural/refill/finite
transitions, app controls, explicit rebuilding and a real expired-lease restart.
A real spoken invocation or configured routine is separate acceptance. Preserve
normal user queues and test only an expressly authorized room.
