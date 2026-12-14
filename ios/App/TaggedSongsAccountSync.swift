import ArrifyCore
import Foundation

protocol TaggedSongsSyncing: Sendable {
    func upload(_ mutations: [TaggedSongMutation], deviceId: UUID, scope: String) async throws -> TaggedSongsAcknowledgement
    func page(scope: String, offset: Int, revision: Int?) async throws -> AccountTaggedSongsPage
}

struct APITaggedSongsSync: TaggedSongsSyncing {
    let api: APIClient
    func upload(_ mutations: [TaggedSongMutation], deviceId: UUID, scope: String) async throws -> TaggedSongsAcknowledgement {
        try await api.synchronizeTaggedSongs(mutations, deviceId: deviceId, scope: scope)
    }
    func page(scope: String, offset: Int, revision: Int?) async throws -> AccountTaggedSongsPage {
        try await api.accountTaggedSongs(scope: scope, offset: offset, revision: revision)
    }
}
