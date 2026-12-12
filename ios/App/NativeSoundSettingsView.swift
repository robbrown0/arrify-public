import SwiftUI
import ArrifyCore

struct NativeSoundSettingsView: View {
    @Bindable var sound: NativeSoundController
    var body: some View {
        Form {
            Section {
                Picker("Volume normalization", selection: value(\.normalization)) {
                    Text("Off").tag(NativeSoundPreferences.Normalization.off)
                    Text("Track").tag(NativeSoundPreferences.Normalization.track)
                    Text("Album").tag(NativeSoundPreferences.Normalization.album)
                }.accessibilityIdentifier("soundNormalization")
                if sound.analyzing { Text("Preparing volume levels…").font(.footnote).foregroundStyle(.secondary) }
            } footer: { Text("Matches playback volume. Album mode preserves the relative volume of songs on the same album.") }
            Section {
                Picker("Equalizer", selection: value(\.equalizer)) {
                    Text("Off").tag(NativeSoundPreferences.Equalizer.off)
                    Text("Bass boost").tag(NativeSoundPreferences.Equalizer.bass)
                    Text("Vocal").tag(NativeSoundPreferences.Equalizer.vocal)
                    Text("Treble boost").tag(NativeSoundPreferences.Equalizer.treble)
                    Text("Warm").tag(NativeSoundPreferences.Equalizer.warm)
                }.accessibilityIdentifier("soundEqualizer")
            } footer: { Text("Applied to music playing on this device.") }
            Section {
                Picker("Song transitions", selection: value(\.transition)) {
                    Text("Off").tag(NativeSoundPreferences.Transition.off)
                    Text("Gapless").tag(NativeSoundPreferences.Transition.gapless)
                    Text("Crossfade").tag(NativeSoundPreferences.Transition.crossfade)
                }.accessibilityIdentifier("soundTransitions")
                if sound.preferences.transition == .crossfade {
                    LabeledContent("Crossfade", value: "\(Int(sound.preferences.crossfadeSeconds)) seconds")
                    Slider(value: value(\.crossfadeSeconds), in: 1...12, step: 1)
                        .accessibilityLabel("Crossfade duration").accessibilityValue("\(Int(sound.preferences.crossfadeSeconds)) seconds")
                }
            } footer: { Text("Gapless keeps songs together. Crossfade blends the end of one song into the next. Pause and your sleep timer always take priority.") }
        }.navigationTitle("Sound").navigationBarTitleDisplayMode(.inline)
            .task { await sound.configure() }
    }
    private func value<Value>(_ path: WritableKeyPath<NativeSoundPreferences, Value>) -> Binding<Value> {
        Binding(get: { sound.preferences[keyPath: path] }, set: { selected in
            var preferences = sound.preferences; preferences[keyPath: path] = selected; sound.set(preferences)
        })
    }
}
