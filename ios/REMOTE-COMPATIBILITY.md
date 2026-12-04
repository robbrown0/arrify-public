# Remote-control presentation compatibility

Reviewed 2026-12-04 UTC. Internal candidate; not yet physically qualified on iPadOS 27.0.2. Presentation changes preserve the existing command calls,
play/skip behavior, ownership authorization and receiver volume authority.

## Apple release-note review

Apple's [iOS/iPadOS 27 notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)
list an AirPlay home-theater PIN/password fix (176462871), a SwiftUI
fullScreenCover/navigationTransition/FocusState keyboard-animation fix
(178421089), and window-resizing fixes involving UIRequiresFullScreen. None
establishes the cause of Arrify's XCTest timeout. Arrify's player presentation
has no navigationTransition in the affected path. Its app already declares a
UILaunchScreen and uses SwiftUI's scene lifecycle. The app deployment target stays
18.0; its separate native remote-media extension remains availability-gated at 27.0.

Apple's [27.2 notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27_2-release-notes)
state that UIView margins default to zero from 27.1; subviews can inherit parent
margins through preservesSuperviewLayoutMargins (186294594). They also identify
a simulator-cloning permissions issue (188407822). Neither documents an Arrify
animation-idle fault or a reason to alter its playback behavior.

SystemVolumeControl intentionally sizes MPVolumeView to explicit bounds, with a
44-point touch area and existing vertical alignment. It does not consume layout
margins. No speculative native-margin change was made: adopting inherited margins
here could introduce a second inset beneath SwiftUI's explicit padding. Validate
native receiver-backed controls on physical hardware before altering that contract.

## Native availability, guarded fallback and legacy lease

The earlier release used a conservative 27.2.1 native-presentation cutover after
user reports of usable native controls on iPhone 27.2.1 and a legacy fallback need
on a then-reported iPad 27.0.1. That was an application policy, not a documented API
minimum or a proven OS defect. The user has now confirmed the iPad is on **27.0.2**;
the historical 27.0.1 report is not current device evidence.

This internal candidate enables the native remote-media path on iOS/iPadOS 27.0+.
Apple's [RemoteMediaSession](https://developer.apple.com/documentation/nowplaying/remotemediasession),
[remote extension](https://developer.apple.com/documentation/nowplaying/remotemediasessionextension),
[media commands](https://developer.apple.com/documentation/nowplaying/mediacommand)
and [book content](https://developer.apple.com/documentation/nowplaying/bookcontent)
APIs used by Arrify are available from 27.0. The retained hosted Xcode 27.1 SDK
interface agrees; no used method requires 27.1 or 27.2.1. Documentation and SDK
annotations were checked on 2026-12-04. This establishes supported API use, not
physical presentation reliability or a resolution of the outstanding extension
crash investigation.

A native framework `internalFailure` during session listing, creation or update
can select the existing ActivityKit path for that owner/epoch/content session.
Before fallback, the native operation queue drains, app remote sessions are ended,
and the system session list must confirm none remain. Cleanup failure fails closed.
Network/authentication failures, ownership conflicts, expired proof, cancellation
and invalid attributes do not select fallback. Existing music and audiobook
fallbacks obtain fresh LAN proof; failed native grants are not reused. The fallback
stays selected for the content session, avoiding alternating cards on every poll.
A new owner/content session, automatic-control toggle or network reconnection can
retry native presentation. Older supported systems retain ActivityKit directly.

Apple's [primary-presentation request](https://developer.apple.com/documentation/nowplaying/remotemediasession/requesttobecomesystemprimary())
is a foreground request, not a guarantee of Lock Screen visibility. Arrify retains
its check for other-app audio and does not treat an ordinary lack of primary
presentation as a reason to create another card. Neither presentation activates
audio on the controlling device. Apple's
[27 release notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)
include production-APNs requirements for remote-session tokens (186036238) and a
resolved visibility issue (183641494); neither establishes a 27.2.1 minimum.

Legacy music Live Activities require fresh same-account LAN verification before
registration. Foreground verification and successful commands renew a 90-second
server authorization lease. APNs updates cannot extend the card's stale date beyond
that lease. Suspension does not itself provide a reliable way for an older ActivityKit
card to renew LAN proof: absent a successful control or foreground renewal, it goes
stale and the server attempts to end it. Push delivery is best effort, so visible
removal timing still belongs to the OS. This limitation must be tested on physical
hardware; it is not resolved by playing silent audio or borrowing another app's session.

## Focused changes

- TabletShell imports ArrifyCore for RemoteControlPolicy. Existing duplicate
  ownership-message suppression remains in both tablet and expanded player paths.
- Below 700 points of actual window width, or with accessibility Dynamic Type,
  navigation moves from the fixed sidebar into an accessible menu. Search,
  destinations and Create playlist remain available; full-width iPad navigation
  retains its existing sidebar.
- TabletPlayerLayout reflows the same metadata, transport and output children
  into rows when less than 700 points are proposed or accessibility text is active.
  It uses the container proposal, never UIScreen.main. Native control identity is
  retained across layout changes; no volume refresh or volume command is added.
- Long tablet titles receive two lines. The takeover banner stacks for accessibility
  sizes. Narrow or accessibility-size expanded players use the existing portrait
  layout and ScrollView instead of squeezing artwork beside controls.

## Timeout evidence, without inferred attribution

`lock-screen-controls-evidence-20261201/ipad-ui-0-b8f1e7c.log` records
`testLongTitlePlayerDismissalRestoresSearchResponsiveness` on the iPad simulator
with Xcode 27.1. After a player dismissal/search interaction, XCTest reported missing
animation-complete notifications at 112.33, 173.36, 237.11 and 298.46 elapsed seconds.
Each followed roughly 60 seconds waiting for app idle. The test exceeded its
300-second allowance; logs continued to query visible controls afterward.

The preceding iPad attempt passed this test in 71.400 seconds; the current source's
iPhone attempt passed in 79.371 seconds. The authorized unchanged retry,
GitHub Actions job 143121473820 on pinned run 46770669921, passed in 64.021 seconds
at 2026-12-02T01:18:52Z. Its log has no corresponding animation-idle timeout line.
The locally exported screenshot manifest contains other test attachments and no
LongTitle entry; it cannot establish which animation kept XCTest busy. No device
hang trace or physical-device reproduction is available in this evidence set.
Treat this as an observed transient automation-idle failure with unresolved cause,
not proof of an Apple defect or a fixed Arrify runtime bug. Keep the test assertions,
time allowances and qualification gates intact.

## Validation

New app tests host the actual TabletPlayerLayout at 1194, 600, 320 and 834 points,
checking bounds, reflow, long large text, minimum control heights and preserved
native child identity. New UI tests use existing remote-owner/long-title fixtures,
check a single ownership banner without duplicate Retry status, accessibility
navigation, and expanded-player reachability across rotation. The project generator
now includes every UITests Swift file; the existing strict shard discovery/audit
remains unchanged.

Local Linux checks: project generation, five shard-tool tests and git diff checks.
UIKit/SwiftUI app tests and UI tests require the macOS/Xcode qualification jobs;
local checks do not substitute for running them. No physical-device results are
claimed here.

Before release, exercise physical iPhone/iPad on the minimum supported OS and
27.x: narrow iPad windows, portrait/landscape, accessibility text, long titles,
keyboard/player dismissal, native volume hit targets and selected-receiver changes.
Keep the sprint's separate suspension, network departure, same-account/same-network,
remote music/book controls and coexistence-with-other-audio requirements. Simulator
layout fixtures cannot validate real AirPlay routes or other apps' audio behavior.

## Internal-candidate acceptance still required

New deterministic coordinator tests cover music/book native selection, cleanup
confirmation before fallback, content-session retry boundaries, fail-closed
network/authorization/proof errors, cancellation, local takeover, Wi-Fi departure
and disabling automatic controls while cleanup is suspended. These tests do not
simulate an actual OS card, APNs delivery or physical LAN discovery. Hosted native
compilation and test execution remain required before internal distribution.

On the confirmed iPadOS 27.0.2 device, and the supported iPhone, test remote music
and audiobooks separately: one card with artwork, play/pause/skip or chapter/seek
actions, foreground-to-lock and extended suspension, explicit takeover, changing
owners, Wi-Fi departure and return, expiry and fresh reauthorization, and coexistence
with another app's audio. Confirm no duplicate native/legacy cards and no route
or volume takeover by the controller. Check an older supported OS still receives
its existing fallback. No physical pass is recorded for this candidate yet.
