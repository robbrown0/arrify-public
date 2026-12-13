#if DEBUG
import Foundation

/// Deterministic presentation fixtures never open the simulator microphone or
/// call Shazam. Native service validation remains a separate physical-device check.
@MainActor final class UITestSongIdentifier: SongIdentifying {
    let mode: String
    private var continuation: CheckedContinuation<SongIdentificationResult, Never>?
    init(mode: String) { self.mode = mode }
    func identify() async -> SongIdentificationResult {
        switch mode {
        case "listening": return await withCheckedContinuation { continuation = $0 }
        case "denied": return .microphoneDenied
        case "pending": return .failed(signature: Data("ui-signature-fixture".utf8))
        default:
            return .match(TaggedSong(id: "12345", title: "Just Like a Pill", artist: "P!nk", artworkURL: nil,
                appleMusicURL: URL(string: "https://music.apple.com/us/song/12345"), shazamURL: nil, discovered: Date()))
        }
    }
    func retry(signature: Data) async -> SongIdentificationResult { .failed(signature: nil) }
    func cancel() { continuation?.resume(returning: .cancelled); continuation = nil }
    func addToShazam(_ song: TaggedSong) async throws {}
}
#endif
