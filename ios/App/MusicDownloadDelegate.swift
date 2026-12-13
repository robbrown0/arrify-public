import Foundation
import ArrifyCore

struct MusicDownloadCompletion: @unchecked Sendable {
    let song: DownloadedSong
    let attempt: String
    let file: URL?
    let url: URL
    let expires: Date
    let etag: String?
    let resumeData: Data?
    let cellular: Bool
    let status: Int
    let verificationFailure: Int
    let error: (any Error)?
}

/// System-managed background transfers own their opaque resume state. The app
/// keeps only a bounded in-memory checkpoint on failures, never a signed URL or
/// Foundation resume blob in its durable metadata or diagnostics.
final class MusicDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Ticket: Sendable {
        let song: DownloadedSong
        let url: URL
        let expires: Date
        let etag: String?
        let cellular: Bool
    }
    private let root: URL
    private let identifier: String
    private let completed: @Sendable (MusicDownloadCompletion) -> Void
    private let progress: @Sendable (String, String, Int64, Int64) -> Void
    private let lock = NSLock()
    private var active = true
    private var songs: [String: DownloadedSong]
    private var origins: Set<String>
    private var tickets: [String: Ticket] = [:]
    private var offsets: [String: Int64] = [:]
    private var staged: [String: URL] = [:]
    private var verificationFailures: [String: Int] = [:]
    private var progressAt: [String: TimeInterval] = [:]
    private var pendingCompletions: Set<String> = []
    private var backgroundEventsFinished = false
    init(root: URL, identifier: String, songs: [String: DownloadedSong], origins: Set<String>,
         progress: @escaping @Sendable (String, String, Int64, Int64) -> Void,
         completed: @escaping @Sendable (MusicDownloadCompletion) -> Void) {
        self.root = root; self.identifier = identifier; self.songs = songs; self.origins = origins
        self.progress = progress; self.completed = completed
    }
    static func origin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, let host = url.host else { return nil }
        return host.lowercased() + ":" + String(url.port ?? 443)
    }
    func invalidate() {
        let files = lock.withLock {
            active = false; tickets.removeAll(); songs.removeAll(); pendingCompletions.removeAll(); verificationFailures.removeAll()
            let files = Array(staged.values); staged.removeAll(); return files
        }
        for file in files { try? FileManager.default.removeItem(at: file) }
        finishBackgroundEventsIfReady()
    }
    func restore(_ task: URLSessionTask) -> (attempt: String, song: DownloadedSong)? {
        lock.withLock {
            guard let (attempt, ticket) = ticket(task) else { return nil }
            return (attempt, ticket.song)
        }
    }
    func acknowledged(_ attempt: String) {
        lock.withLock { _ = pendingCompletions.remove(attempt) }
        finishBackgroundEventsIfReady()
    }
    private func finishBackgroundEventsIfReady() {
        let finish = lock.withLock {
            guard backgroundEventsFinished, pendingCompletions.isEmpty else { return false }
            backgroundEventsFinished = false
            return true
        }
        if finish { Task { @MainActor [identifier] in AudiobookBackgroundEvents.finish(identifier) } }
    }
    func cleanStaging() {
        lock.withLock {
            guard active, let files = try? FileManager.default.contentsOfDirectory(at: root.appending(path: "staging"), includingPropertiesForKeys: nil) else { return }
            let keep = Set(tickets.keys).union(pendingCompletions)
            for file in files where file.pathExtension == "tmp" && !keep.contains(file.deletingPathExtension().lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
    func register(_ ticket: Ticket, attempt: String) {
        lock.withLock {
            guard active else { return }
            songs[ticket.song.key] = ticket.song
            if let origin = Self.origin(ticket.url) { origins.insert(origin) }
            tickets[attempt] = ticket
        }
    }
    /// Call under lock. On process relaunch the immutable collection snapshot
    /// proves expected bytes, while the background-session identifier scopes the
    /// task to this account. A task description carries no secret.
    private func ticket(_ task: URLSessionTask) -> (String, Ticket)? {
        guard active, let description = task.taskDescription else { return nil }
        let parts = description.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let uuid = UUID(uuidString: String(parts[1])),
              uuid.uuidString.lowercased() == String(parts[1]), let song = songs[String(parts[0])], song.valid else { return nil }
        let attempt = String(parts[1])
        if let ticket = tickets[attempt], ticket.song.key == song.key { return (attempt, ticket) }
        guard let url = task.originalRequest?.url, let origin = Self.origin(url), origins.contains(origin),
              var relative = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        relative.scheme = nil; relative.host = nil; relative.port = nil
        guard let path = relative.string,
              (try? Endpoint("https://validation.invalid").musicDownloadURL(path, trackId: song.id)) != nil else { return nil }
        let value = Ticket(song: song, url: url, expires: .distantPast, etag: nil,
                           cellular: task.originalRequest?.allowsCellularAccess ?? false)
        tickets[attempt] = value
        return (attempt, value)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        lock.withLock {
            guard let (attempt, ticket) = ticket(downloadTask), fileOffset >= 0, fileOffset < ticket.song.sizeBytes,
                  expectedTotalBytes == ticket.song.sizeBytes else { return }
            offsets[attempt] = fileOffset
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard let (attempt, ticket) = ticket(downloadTask), now - (progressAt[attempt] ?? 0) >= 0.25 else { return }
            progressAt[attempt] = now
            progress(ticket.song.key, attempt, min(ticket.song.sizeBytes, max(0, totalBytesWritten)), ticket.song.sizeBytes)
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.withLock {
            guard let (attempt, ticket) = ticket(downloadTask) else { return }
            // Fixed numeric stages expose no song, path, URL or capability:
            // 1=response, 2=validator, 3=size, 4=range, 5=local staging.
            guard let response = downloadTask.response as? HTTPURLResponse,
                  response.url == ticket.url, [200, 206].contains(response.statusCode) else {
                verificationFailures[attempt] = 1; return
            }
            guard let etag = response.value(forHTTPHeaderField: "ETag"),
                  !etag.isEmpty, !etag.hasPrefix("W/"), ticket.etag == nil || ticket.etag == etag else {
                verificationFailures[attempt] = 2; return
            }
            guard
                  let bytes = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(bytes) == ticket.song.sizeBytes else { verificationFailures[attempt] = 3; return }
            if response.statusCode == 206 {
                guard let offset = offsets[attempt],
                      response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(ticket.song.sizeBytes - 1)/\(ticket.song.sizeBytes)" else {
                    verificationFailures[attempt] = 4; return
                }
            }
            let destination = root.appending(path: "staging/" + attempt + ".tmp")
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
                staged[attempt] = destination
            } catch { verificationFailures[attempt] = 5 }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result: MusicDownloadCompletion? = lock.withLock {
            guard let (attempt, ticket) = ticket(task) else { return nil }
            let response = task.response as? HTTPURLResponse
            let validator = response?.value(forHTTPHeaderField: "ETag") ?? ticket.etag
            let opaque = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            let result = MusicDownloadCompletion(song: ticket.song, attempt: attempt, file: staged.removeValue(forKey: attempt),
                url: ticket.url, expires: ticket.expires, etag: validator, resumeData: opaque,
                cellular: ticket.cellular, status: response?.statusCode ?? 0,
                verificationFailure: verificationFailures.removeValue(forKey: attempt) ?? 0, error: error)
            pendingCompletions.insert(attempt)
            tickets.removeValue(forKey: attempt); offsets.removeValue(forKey: attempt); progressAt.removeValue(forKey: attempt)
            return result
        }
        if let result { completed(result) }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // The delegate callback hands publication to an async file actor. Do
        // not tell iOS the wakeup is finished until that work is acknowledged;
        // otherwise suspension can leave only a staging file and no receipt.
        lock.withLock { backgroundEventsFinished = true }
        finishBackgroundEventsIfReady()
    }
}
