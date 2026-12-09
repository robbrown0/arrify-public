import SwiftUI
import ArrifyCore

struct ListeningCacheSettings: View {
    @Bindable var playback: PlaybackCoordinator
    @State private var selection = 2.0
    @State private var readySeconds = 0.0
    @State private var measuredPosition = 0.0
    private var coverageKey: AudioCache.CoverageKey {
        playback.cache.coverageKey(state: playback.state, position: playback.position, currentDuration: playback.duration)
    }
    private let sizes = MusicCacheSize.allCases
    private var selected: MusicCacheSize { sizes[min(sizes.count - 1, max(0, Int(selection.rounded())))] }
    private func label(_ size: MusicCacheSize) -> String {
        switch size { case .off: "Off"; case .small: "Small · 256 MB"; case .medium: "Medium · 512 MB"; case .large: "Large · 1 GB" }
    }
    private func commit() {
        guard playback.resilience.options.cacheSize != selected else { return }
        playback.resilience.options.cacheSize = selected
    }
    var body: some View {
        Form {
            Section {
                HStack { Text("Music cache"); Spacer(); Text(label(selected)).foregroundStyle(.secondary) }
                Slider(value: $selection, in: 0...3, step: 1, onEditingChanged: { editing in if !editing { commit() } })
                    .accessibilityLabel("Music cache size")
                    .accessibilityValue(label(selected))
                    .accessibilityIdentifier("musicCacheSize")
                HStack { Text("Off"); Spacer(); Text("Small"); Spacer(); Text("Medium"); Spacer(); Text("Large") }
                    .font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Arrify saves upcoming music while you listen. With a strong connection, it fills the selected space as the queue allows. Files in use stay safe while a smaller limit takes effect.")
                    .font(.footnote).foregroundStyle(.secondary)
                LabeledContent("Space used", value: ByteCountFormatter.string(fromByteCount: Int64(playback.cache.downloadedBytes), countStyle: .memory))
                let seconds = max(0, readySeconds - max(0, playback.position - measuredPosition))
                LabeledContent("Ready ahead", value: seconds >= 60 ? "At least \(Int(seconds / 60)) min" : seconds > 0 ? "Less than a minute" : "Not yet measured")
                Text("Ready ahead counts complete files with known duration in the current queue. Completed music stays available after restarting Arrify and is cleared when you sign out. Downloaded audiobooks are stored separately.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Cache using cellular data", isOn: Binding(get: { playback.resilience.options.cellularPrefetch }, set: { playback.resilience.options.cellularPrefetch = $0 }))
                Text("Off by default. When enabled, a fast cellular connection can fill your selected cache. Low Data Mode pauses extra caching. Your streaming quality stays unchanged.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Connection reliability") {
                Toggle("Smooth network transitions", isOn: Binding(get: { playback.resilience.options.multipath }, set: { playback.resilience.options.multipath = $0 }))
                Text("Use supported connections to help downloads and playback requests transition between Wi-Fi and cellular. Server and system support are required.").font(.footnote).foregroundStyle(.secondary)
                Toggle("Prepare for poor coverage", isOn: Binding(get: { playback.resilience.options.predictions }, set: { playback.resilience.options.predictions = $0 }))
                Text("When supported, cellular predictions help prepare more upcoming music within your cache limit. Arrify also adapts to observed connection performance.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Listening cache")
        .onAppear { selection = Double(sizes.firstIndex(of: playback.resilience.options.cacheSize) ?? 2) }
        .onDisappear { commit() }
        .task(id: coverageKey) {
            // Validate local file sizes outside the SwiftUI render pass. The
            // displayed amount counts down between these bounded snapshots.
            measuredPosition = playback.position
            readySeconds = playback.cache.coverage(state: playback.state, position: measuredPosition, currentDuration: playback.duration)
        }
        // VoiceOver adjustments don't always produce a drag-ended callback.
        .onChange(of: selection) { if UIAccessibility.isVoiceOverRunning { commit() } }
    }
}
