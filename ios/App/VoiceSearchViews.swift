import SwiftUI
@preconcurrency import Intents

struct VoiceSearchButton: View {
    let model: AppModel
    let onQuery: @MainActor (String) -> Void
    var body: some View {
        Button { model.beginVoiceSearch(onQuery: onQuery) } label: {
            Image(systemName: "mic.fill").frame(minWidth: 44, minHeight: 44)
        }.foregroundStyle(.green).accessibilityLabel("Search with your voice")
            .accessibilityHint("Speak a song, artist, album, playlist or audiobook")
            .accessibilityIdentifier("voiceSearch")
    }
}

struct VoiceSearchView: View {
    let store: VoiceSearchStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        NavigationStack {
            ScrollView {
            VStack(spacing: 24) {
                Image(systemName: "waveform").font(.system(size: 56)).foregroundStyle(.green)
                    .symbolEffect(.variableColor, options: .repeating, isActive: store.phase == .listening && !reduceMotion)
                    .accessibilityHidden(true)
                switch store.phase {
                case .preparing: ProgressView("Getting ready…")
                case .listening:
                    Text("Listening…").font(.title2.bold())
                    Text(store.transcript.isEmpty ? "Say a song, artist, album or audiobook." : store.transcript)
                        .font(.title3).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .accessibilityIdentifier("voiceSearchTranscript")
                    Button("Search", systemImage: "magnifyingglass") { store.finish() }
                        .buttonStyle(.borderedProminent).disabled(store.transcript.isEmpty)
                case .denied:
                    Text("Voice search needs permission").font(.title2.bold())
                    Text("Allow microphone and speech recognition access in Settings. You can also type your search.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if let url = URL(string: UIApplication.openSettingsURLString) { Link("Open Settings", destination: url).buttonStyle(.bordered) }
                case .carPlay:
                    Text("Use Siri in CarPlay").font(.title2.bold())
                    Text("Open Search in CarPlay and choose Siri, or ask Siri to play something in Arrify.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                case .unavailable, .noSpeech, .idle:
                    Text(store.phase == .unavailable ? "Voice search is unavailable" : "Didn’t catch that").font(.title2.bold())
                    Text("Try again, or type in the search field.").foregroundStyle(.secondary)
                    Button("Try again", systemImage: "mic.fill") { store.retry() }.buttonStyle(.borderedProminent)
                }
            }.padding(28).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
                .navigationTitle("Voice search").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { store.cancel() } } }
        }.preferredColorScheme(.dark).presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large]).presentationDragIndicator(.visible)
            .interactiveDismissDisabled(store.phase == .listening || store.phase == .preparing)
    }
}

/// Siri permission is separate from speech dictation. Ask only when the user
/// chooses this action; opening Search or connecting CarPlay never prompts.
struct SiriAuthorizationRow: View {
    @State private var status = Self.authorizationStatus()
    @State private var requesting = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Group {
            if status == .authorized {
                Label("Use Arrify with Siri", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Try “Play my playlist in Arrify” or “Resume my audiobook in Arrify.”").font(.footnote).foregroundStyle(.secondary)
            } else if status == .notDetermined {
                Button {
                    requesting = true
                    Task { @MainActor in
                        status = await VoiceSearchCallbacks.siriAuthorization()
                        requesting = false
                    }
                } label: { Label("Use Arrify with Siri", systemImage: "waveform") }
                    .disabled(requesting).accessibilityIdentifier("enableSiri")
                Text("Ask Siri to find and play music or audiobooks, including in CarPlay.").font(.footnote).foregroundStyle(.secondary)
            } else if status == .restricted {
                Label("Siri is unavailable on this device", systemImage: "waveform")
                    .foregroundStyle(.secondary)
            } else {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) { Label("Allow Siri in Settings", systemImage: "waveform") }
                }
                Text("Siri access is turned off for Arrify.").font(.footnote).foregroundStyle(.secondary)
            }
        }.onChange(of: scenePhase) { _, phase in
            if phase == .active { status = Self.authorizationStatus() }
        }
    }

    private static func authorizationStatus() -> INSiriAuthorizationStatus {
        #if targetEnvironment(simulator)
        // CI simulator apps are unsigned. INPreferences raises an Objective-C
        // exception without the Siri entitlement, including for this read.
        // Signed device archives must still carry the required entitlement.
        return .restricted
        #else
        return INPreferences.siriAuthorizationStatus()
        #endif
    }
}
