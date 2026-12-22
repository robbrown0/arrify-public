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
