import SwiftUI

struct DownloadedPlaybackConflictView: View {
    @Bindable var playback: PlaybackCoordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Playback changed on another device.").font(.subheadline.weight(.semibold))
            HStack {
                Button("Keep playing here") { Task { await playback.keepDownloadedPlaybackHere() } }
                Spacer()
                Button("Follow other device") { Task { await playback.followDownloadedPlaybackElsewhere() } }
            }.font(.subheadline).tint(.green).frame(minHeight: 44)
        }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("downloadedPlaybackConflict")
    }
}
