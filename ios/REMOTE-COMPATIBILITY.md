# Remote-control presentation compatibility

Reviewed 2026-12-02 UTC. Presentation changes preserve the existing command calls,
play/skip behavior, ownership authorization and receiver volume authority.

## Apple release-note review

Apple's [iOS/iPadOS 27 notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)
list an AirPlay home-theater PIN/password fix (176462871), a SwiftUI
fullScreenCover/navigationTransition/FocusState keyboard-animation fix
(178421089), and window-resizing fixes involving UIRequiresFullScreen. None
establishes the cause of Arrify's XCTest timeout. Arrify's player presentation
has no navigationTransition in the affected path. Its app already declares a
UILaunchScreen and uses SwiftUI's scene lifecycle. The app deployment target stays
18.0; its separate native remote-media extension remains availability-gated at27.0.

Apple's [27.2 notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27_2-release-notes)
state that UIView margins default to zero from27.1; subviews can inherit parent
margins through preservesSuperviewLayoutMargins (186294594). They also identify
a simulator-cloning permissions issue (188407822). Neither documents an Arrify
animation-idle fault or a reason to alter its playback behavior.

SystemVolumeControl intentionally sizes MPVolumeView to explicit bounds, with a
44-point touch area and existing vertical alignment. It does not consume layout
margins. No speculative native-margin change was made: adopting inherited margins
here could introduce a second inset beneath SwiftUI's explicit padding. Validate
native receiver-backed controls on physical hardware before altering that contract.

## Focused changes

- TabletShell imports ArrifyCore for RemoteControlPolicy. Existing duplicate
  ownership-message suppression remains in both tablet and expanded player paths.
- Below700 points of actual window width, or with accessibility Dynamic Type,
  navigation moves from the fixed sidebar into an accessible menu. Search,
  destinations and Create playlist remain available; full-width iPad navigation
  retains its existing sidebar.
- TabletPlayerLayout reflows the same metadata, transport and output children
  into rows when less than700 points are proposed or accessibility text is active.
  It uses the container proposal, never UIScreen.main. Native control identity is
  retained across layout changes; no volume refresh or volume command is added.
- Long tablet titles receive two lines. The takeover banner stacks for accessibility
  sizes. Narrow or accessibility-size expanded players use the existing portrait
  layout and ScrollView instead of squeezing artwork beside controls.

## Timeout evidence, without inferred attribution

`lock-screen-controls-evidence-20261201/ipad-ui-0-b8f1e7c.log` records
`testLongTitlePlayerDismissalRestoresSearchResponsiveness` on the iPad simulator
with Xcode27.1. After a player dismissal/search interaction, XCTest reported missing
animation-complete notifications at112.33,173.36,237.11 and298.46 elapsed seconds.
Each followed roughly60 seconds waiting for app idle. The test exceeded its
300-second allowance; logs continued to query visible controls afterward.

The preceding iPad attempt passed this test in71.400 seconds; the current source's
iPhone attempt passed in79.371 seconds. The authorized unchanged retry,
GitHub Actions job143121473820 on pinned run46770669921, passed in64.021 seconds
at2026-12-02T01:18:52Z. Its log has no corresponding animation-idle timeout line.
The locally exported screenshot manifest contains other test attachments and no
LongTitle entry; it cannot establish which animation kept XCTest busy. No device
hang trace or physical-device reproduction is available in this evidence set.
Treat this as an observed transient automation-idle failure with unresolved cause,
not proof of an Apple defect or a fixed Arrify runtime bug. Keep the test assertions,
time allowances and qualification gates intact.

## Validation

New app tests host the actual TabletPlayerLayout at1194,600,320 and834 points,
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
