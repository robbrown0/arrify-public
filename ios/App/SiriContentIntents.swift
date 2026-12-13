import AppIntents
import ArrifyCore
import Foundation

struct ArrifyContentEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Music or audiobook"
    static var defaultQuery: ArrifyContentQuery { ArrifyContentQuery() }
    let reference: SiriContentReference
    var id: String { reference.id }
    @Property(title: "Name") var name: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(reference.detail)")
    }
    init(reference: SiriContentReference) { self.reference = reference; self.name = reference.title }
}

struct ArrifyContentQuery: EntityStringQuery {
    func entities(matching string: String) async throws -> [ArrifyContentEntity] {
        let resolver = try await SiriContentResolver.live()
        return try await resolver.matching(string).map(ArrifyContentEntity.init)
    }
    func suggestedEntities() async throws -> [ArrifyContentEntity] { try await entities(matching: "") }
    func entities(for identifiers: [String]) async throws -> [ArrifyContentEntity] {
        let resolver = try await SiriContentResolver.live()
        let selected = Array(identifiers.prefix(32))
        let resolve: @Sendable (String) async throws -> ArrifyContentEntity? = { id in
            guard let value = try await resolver.resolve(id) else { return nil }
            return ArrifyContentEntity(reference: value)
        }
        return try await withThrowingTaskGroup(of: ArrifyContentEntity?.self) { group in
            var iterator = selected.makeIterator(), results: [String: ArrifyContentEntity] = [:]
            for _ in 0..<4 { if let id = iterator.next() { group.addTask { try await resolve(id) } } }
            while let result = try await group.next() {
                if let result { results[result.id] = result }
                if let id = iterator.next() { group.addTask { try await resolve(id) } }
            }
            return selected.compactMap { results[$0] }
        }
    }
}

struct PlayNamedContentIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play music or audiobook"
    static let description = IntentDescription("Play a song, artist, album, playlist, channel or audiobook from your Arrify library.")
    @Parameter(title: "Music or audiobook") var content: ArrifyContentEntity
    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$content)") }
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.playNamed(content.reference))
        return .result()
    }
}
