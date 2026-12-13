import Foundation

/// Small, non-replayable preparation records. These never grant playback
/// authority or replace the confirmed music checkpoint on restoration.
actor SoundTransitionStorage {
    static let shared = SoundTransitionStorage()
    struct Marker: Codable, Sendable {
        let id: UUID
        let current: Int
        let next: Int
        let source: String?
        let localQueue: UUID?
        let occurrence: UUID?
        let ownerEpoch: Int?
        let playID: Int?
    }
    private var cleaned: Set<URL> = []
    func prepare(_ marker: Marker, at file: URL) -> Bool {
        guard file.isFileURL, file.lastPathComponent == marker.id.uuidString + ".sound-stage",
              marker.current > 0, marker.next > 0,
              let bytes = try? JSONEncoder().encode(marker), bytes.count < 4096 else { return false }
        // Never create a missing audio directory: logout/removal must not be
        // undone by a delayed preparation. Unique names cannot overwrite a
        // newer arm. An interrupted write is ignored by restoration.
        let root = file.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.path) else { return false }
        if cleaned.insert(root).inserted {
            let files = (try? FileManager.default.contentsOfDirectory(at: root,
                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for old in files where old.pathExtension == "sound-stage" {
                if let date = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   date < Date().addingTimeInterval(-86400) { try? FileManager.default.removeItem(at: old) }
            }
            if cleaned.count > 128 { cleaned = [root] }
        }
        do {
            try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]); return true
        } catch { return false }
    }
    func remove(_ file: URL) { if file.pathExtension == "sound-stage" { try? FileManager.default.removeItem(at: file) } }
}
