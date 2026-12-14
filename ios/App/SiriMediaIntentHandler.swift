import Foundation
import ArrifyCore
@preconcurrency import Intents

/// SiriKit media handling runs in the existing app (iOS14+), using the same
/// authenticated API actor and players. Resolution is read-only; playback starts
/// only after Siri has resolved an explicit request or disambiguation choice.
final class SiriMediaIntentHandler: NSObject, INPlayMediaIntentHandling, @unchecked Sendable {
    struct Request: Sendable {
        var identifiers: [String] = []
        var query = ""
        var audiobook = false
        var resumeCurrent = true
        var shuffled = false
        var supported = true
        var validPlayback: Bool { supported && (!shuffled || !identifiers.isEmpty || !query.isEmpty) }
        init(identifiers: [String] = [], query: String = "", audiobook: Bool = false, shuffled: Bool = false, supported: Bool = true) {
            self.identifiers = identifiers; self.query = query; self.audiobook = audiobook; self.shuffled = shuffled; self.supported = supported
        }
        init(_ intent: INPlayMediaIntent) {
            identifiers = (intent.mediaItems ?? []).compactMap(\.identifier)
            shuffled = intent.playShuffled == true
            let search = intent.mediaSearch
            audiobook = search?.mediaType == .audioBook
            resumeCurrent = search == nil || search?.mediaType == .unknown
            var name = search?.mediaName ?? intent.mediaItems?.first?.title ?? ""
            var artist = search?.artistName ?? ""
            var kind: String
            switch search?.mediaType {
            case .song: kind = "song"
            case .album: kind = "album"
            case .artist: kind = "artist"
            case .playlist: kind = "playlist"
            case .musicStation: kind = "channel"
            case .audioBook: kind = "audiobook"
            default: kind = ""
            }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if kind == "album" { name = search?.albumName ?? "" }
                else if !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    kind = "artist"; name = artist; artist = ""
                }
            }
            if kind == "artist" { artist = "" }
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                query = [kind, name, artist].filter { !$0.isEmpty }.joined(separator: " ")
            }
            supported = (intent.mediaItems?.count ?? 0) <= 1 && [.unknown, .now].contains(intent.playbackQueueLocation)
                && [.unknown, .none].contains(intent.playbackRepeatMode)
                && (intent.playbackSpeed == nil || intent.playbackSpeed == 1)
                && (search?.genreNames?.isEmpty ?? true) && (search?.moodNames?.isEmpty ?? true)
        }
    }
    enum Selection: Sendable { case content(SiriContentReference, shuffle: Bool), resumeCurrent, resumeMusic, resumeAudiobook }
    typealias Search = @Sendable (String) async throws -> [SiriContentReference]
    typealias Resolve = @Sendable (String) async throws -> SiriContentReference?
    typealias Play = @Sendable (Selection) async throws -> Void
    private let search: Search
    private let resolve: Resolve
    private let play: Play
    init(search: @escaping Search, resolve: @escaping Resolve, play: @escaping Play) {
        self.search = search; self.resolve = resolve; self.play = play
    }
    @MainActor convenience init(model: AppModel) {
        self.init(search: { [weak model] query in
            guard let model else { throw SiriPlaybackError.signIn }
            let resolver = try await SiriContentResolver(api: model.api, downloadsRoot: model.musicDownloads.baseDirectory)
            return try await resolver.matching(query)
        }, resolve: { [weak model] identifier in
            guard let model else { throw SiriPlaybackError.signIn }
            let resolver = try await SiriContentResolver(api: model.api, downloadsRoot: model.musicDownloads.baseDirectory)
            return try await resolver.resolve(identifier)
        }, play: { [weak model] selection in
            guard let model else { throw SiriPlaybackError.signIn }
            switch selection {
            case .content(let reference, let shuffle): try await model.performSiri(.playNamed(reference, shuffle: shuffle))
            case .resumeCurrent: try await model.resumeSiriCurrentMedia()
            case .resumeMusic: try await model.performSiri(.resumeMusic)
            case .resumeAudiobook: try await model.performSiri(.resumeAudiobook)
            }
        })
    }
    func candidates(for request: Request) async throws -> [SiriContentReference] {
        guard request.validPlayback else { throw SiriPlaybackError.chooseMedia }
        if let identifier = request.identifiers.first {
            guard identifier.hasPrefix("arrify-v1."), let content = try await resolve(identifier) else { return [] }
            return [content]
        }
        guard !request.query.isEmpty else { return [] }
        let query = String(request.query.prefix(200)), search = search
        return try await withThrowingTaskGroup(of: [SiriContentReference].self) { group in
            group.addTask { Array(try await search(query).prefix(6)) }
            group.addTask { try await Task.sleep(for: .seconds(7)); throw SiriPlaybackError.chooseMedia }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }
    func resolveMediaItems(for intent: INPlayMediaIntent) async -> [INPlayMediaMediaItemResolutionResult] {
        let request = Request(intent)
        guard request.validPlayback else { return [.unsupported()] }
        if request.identifiers.isEmpty, request.query.isEmpty { return [.notRequired()] }
        do {
            let matches = try await candidates(for: request), items = matches.map(Self.mediaItem)
            if items.count == 1 { return INPlayMediaMediaItemResolutionResult.successes(with: items) }
            guard !items.isEmpty else { return [.unsupported()] }
            return [INPlayMediaMediaItemResolutionResult(mediaItemResolutionResult: .disambiguation(with: items))]
        } catch { return [.unsupported()] }
    }
    func perform(_ request: Request) async throws {
        guard request.validPlayback else { throw SiriPlaybackError.chooseMedia }
        if request.identifiers.isEmpty, request.query.isEmpty {
            try await play(request.audiobook ? .resumeAudiobook : request.resumeCurrent ? .resumeCurrent : .resumeMusic)
            return
        }
        let matches = try await candidates(for: request)
        guard matches.count == 1, let content = matches.first else { throw SiriPlaybackError.chooseMedia }
        guard !request.shuffled || ![SiriContentKind.audiobook, .channel].contains(content.kind) else { throw SiriPlaybackError.chooseMedia }
        try await play(.content(content, shuffle: request.shuffled))
    }
    func handle(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        do {
            try await perform(Request(intent))
            return INPlayMediaIntentResponse(code: .success, userActivity: nil)
        } catch {
            return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
        }
    }
    private static func mediaItem(_ reference: SiriContentReference) -> INMediaItem {
        let type: INMediaItemType = switch reference.kind {
        case .song: .song
        case .album: .album
        case .artist: .artist
        case .playlist, .collection: .playlist
        case .channel: .musicStation
        case .audiobook: .audioBook
        }
        let title = reference.subtitle.isEmpty ? reference.title : reference.title + " — " + reference.subtitle
        return INMediaItem(identifier: reference.id, title: title, type: type, artwork: nil)
    }
}
