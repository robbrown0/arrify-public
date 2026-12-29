# Catalog rotation responsiveness

A user-supplied build 89 report on iOS 27.3.1 records a FRONTBOARD
`0x8BADF00D` scene-update termination after a ten-second deadline. The main
thread was sampled in SwiftUI layout and AttributeGraph updates while UIKit
was animating rotation. This identifies the termination mechanism and context;
the sampled system stack does not identify a unique Arrify source line.

`SongRow` now owns one information view, one popularity group and one action
group. `SongRowLayout` measures the small control groups and places the same
children beside or below the information using the proposed width. It does not
create alternate menu/sheet trees, replace controls on width changes, or publish
measured geometry into view state. Larger accessibility text uses separate rows;
SwiftUI's automatic right-to-left placement reverses the same coordinates once,
without an additional manual mirror. Existing action state and targets stay
inside the same child views.

The shared row is used in Songs, album and artist recording details, and search
results. Album cover grids and album/artist list entries retain their own existing
layouts. Rotation does not introduce metadata requests, audio restarts or changes
to catalog identity, files, embedded tags or server integrations.

Hosted layout regressions check one native menu across repeated width changes,
non-overlap, target size, accessibility and narrow/wide right-to-left placement. UI regressions
cover idle/playing Songs, manual scrolling, populated rows, foreground return,
phone and tablet search keyboards, Albums grid/list, artist albums and All songs,
favorite/menu controls, collection actions, distinct selections and Back navigation.
Debug fixtures remain excluded from Release builds.

Detail-screen tests scroll past the artwork header before requiring the recording
cell, and scroll back up for collection actions. Native List cells can be absent
from the accessibility hierarchy until their part of the list is revealed; waiting
without scrolling does not test whether that recording exists or remains usable.

Full app and UI qualification on both devices remains mandatory before TestFlight
upload. Swift syntax parsing on Linux is an additional check and does not replace
an Apple SDK build or runtime validation. Physical iOS 27.3.1 acceptance is needed
before declaring the reported device crash resolved; an available iOS 27.2
simulator pass alone is insufficient.

References: [Apple watchdog terminations](https://developer.apple.com/documentation/xcode/addressing-watchdog-terminations),
[custom layouts](https://developer.apple.com/documentation/swiftui/layout),
[ViewThatFits](https://developer.apple.com/documentation/swiftui/viewthatfits),
and [automatic layout direction](https://developer.apple.com/documentation/swiftui/layoutdirection).
