import SwiftUI
import ArrifyCore

struct PlaybackOption: Identifiable {
    let id: String
    let title: String
    static func sleepOptions(end: String) -> [Self] {
        MusicSleepTimer.presetMinutes.map { Self(id: String($0), title: MusicSleepTimer.durationLabel($0)) }
            + [Self(id: "end", title: end), Self(id: "off", title: "Off")]
    }
    static let speeds = [0.5, 0.75, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3].map {
        Self(id: String($0), title: String(format: "%g×", $0))
    }
}

/// Player options use a stable sheet with large rows, rather than a compact
/// dropdown that hides both the feature's name and its current value.
struct PlaybackOptionsSheet: View {
    let title: String
    let selected: String
    let options: [PlaybackOption]
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List(options) { option in
                Button {
                    choose(option.id)
                    dismiss()
                } label: {
                    HStack(spacing: 16) {
                        Text(option.title).foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        if selected == option.id {
                            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.green)
                        }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityAddTraits(selected == option.id ? .isSelected : [])
                    .accessibilityIdentifier("playbackOption-\(option.id)")
            }.listStyle(.insetGrouped)
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.tint(.green).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}

struct PlayerOptionButton: View {
    let title: String
    let value: String
    let symbol: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                    Text(value).monospacedDigit()
                }.font(.subheadline.weight(.semibold))
                Text(title).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, minHeight: 56)
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).foregroundStyle(active ? Color.green : Color.primary)
            .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value)
    }
}
