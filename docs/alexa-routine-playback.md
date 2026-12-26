# Alexa routine playback on Sonos

A bedtime routine playing a single Rain recording reached Sonos successfully,
but Alexa omitted `AudioPlayer.PlaybackStarted` for the new occurrence. It sent
a delayed failure for the previous occurrence instead. The renderer was
`PLAYING` with the newly authorized Arrify media URL, while the custom skill's
bookkeeping remained unstarted. The native metadata handoff therefore never
ran, leaving the Sonos controller with no title, artwork or progress.

The handoff can now corroborate a missing callback using actual Sonos reads.
This requires the current process to have accepted a new, authenticated Play
request, the exact signed current occurrence on one observed coordinator, and
healthy `PLAYING` transport on a second read. The original thirty-second
intent deadline, account and household checks, source fingerprints, native
registration proof and consume-before-send rules still apply. Cached replies,
restarts, stale observations, changed items or controls, terminal events for
the same item, ambiguous receivers and unhealthy transport do not grant
permission. No Alexa lifecycle event is fabricated and playlist order and
the selected playback position are preserved.

Regression tests cover a single three-hour recording wrapped in a Sonos cloud
queue, zero duration reported by the legacy renderer, absent Started, an old
item failure, duplicate requests, restart and prewrite recovery, and account,
source, lifecycle, transport and control changes. Tests use isolated data and
fake receivers; live routine acceptance remains a separate check.

A subsequent routine did send Started, but its native handoff stopped before
selection after incomplete speaker replies. Native admission now has a bounded
six-second background read budget instead of sharing three seconds across all
source, household and service checks. Individual speaker RPCs still have their
1.5-second cap, shorter caller deadlines still apply, and the original Play
expires after thirty seconds. Property failures log only the allowlisted action
and exception class. Delayed-read regression tests cover the real background
tick, a complete handoff, a shorter caller deadline, and one-use writes.
The longer budget applies only to a fresh current native music Play; older
queue preparation and Resume keep their three-second worker budget.

A traced live retry reached the final source read after registration with its
read budget exhausted. The physical-start snapshot is now reused within that
same admission, and the redundant source read before registration is removed.
A complete fresh source read after registration still has to match the original
fingerprint before the one-use switch can be consumed. Source, playback state,
item, control and account changes still prevent the switch. The six-second read
budget and original thirty-second intent deadline are unchanged.
