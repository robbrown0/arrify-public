import Foundation
import ShazamKit
import AVFoundation

/// ShazamKit owns capture. Do not reconfigure Arrify's shared playback session,
/// select a route, pause a player, or prepare the microphone at app launch.
@MainActor final class ShazamSongIdentifier: SongIdentifying {
    private var managed: SHManagedSession?
    private var generation = UUID()
    func identify() async -> SongIdentificationResult {
        cancel()
        let ticket = generation
        guard await AVAudioApplication.requestRecordPermission() else { return .microphoneDenied }
        guard ticket == generation, !Task.isCancelled else { return .cancelled }
        let session = SHManagedSession()
        managed = session
        defer { session.cancel(); if ticket == generation { managed = nil } }
        let result = await session.result()
        guard ticket == generation, !Task.isCancelled else { return .cancelled }
        return Self.convert(result)
    }
    func retry(signature data: Data) async -> SongIdentificationResult {
        guard let signature = Self.signature(data) else { return .noMatch }
        let result = await SHSession().result(from: signature)
        guard !Task.isCancelled else { return .cancelled }
        return Self.convert(result)
    }
    func cancel() {
        generation = UUID()
        managed?.cancel(); managed = nil
    }
    func addToShazam(_ song: TaggedSong) async throws {
        guard song.valid else { throw TaggedSongsFiles.Failure.unreadable }
        // Invoked only by the explicit, explained Add to Shazam library action.
        try await SHLibrary.default.addItems([SHMediaItem(properties: [.shazamID: song.id])])
    }
    private static func signature(_ data: Data) -> SHSignature? {
        guard !data.isEmpty, data.count <= TaggedSongsFiles.maximumSignatureBytes,
              let signature = try? SHSignature(dataRepresentation: data),
              signature.duration.isFinite, signature.duration >= 3, signature.duration <= 60 else { return nil }
        return signature
    }
    private static func convert(_ result: SHSession.Result) -> SongIdentificationResult {
        switch result {
        case .match(let match):
            guard let media = match.mediaItems.first, let id = media.shazamID, let title = media.title else { return .failed(signature: nil) }
            let song = TaggedSong(id: id, title: title, artist: media.artist ?? "Unknown artist",
                artworkURL: media.artworkURL, appleMusicURL: media.appleMusicURL, shazamURL: media.webURL, discovered: Date())
            return song.valid ? .match(song) : .failed(signature: nil)
        case .noMatch: return .noMatch
        case .error(let failure, let signature):
            let data = signature.dataRepresentation
            let usable = Self.signature(data) != nil
            let error = failure as NSError
            let kind: String
            switch error.domain {
            case SHErrorDomain: kind = "shazam"
            case NSURLErrorDomain: kind = "network"
            case AVFoundationErrorDomain, NSOSStatusErrorDomain: kind = "audio"
            default: kind = "other"
            }
            // Numeric codes help distinguish catalog/service, capture and network
            // failures. Never log descriptions, metadata, signatures or URLs.
            PlaybackDiagnostics.event("song-identification-error kind=\(kind) code=\(error.code) signature=\(usable)")
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSURLErrorDomain {
                PlaybackDiagnostics.event("song-identification-underlying kind=network code=\(underlying.code)")
            }
            return .failed(signature: usable ? data : nil)
        @unknown default: return .failed(signature: nil)
        }
    }
}
