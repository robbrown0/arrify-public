import Foundation
import UIKit
import CryptoKit

/// Generic actions carry no media/account identifiers in the Home Screen menu.
enum HomeScreenQuickAction: String, Sendable {
    case music = "com.robnets.arrify.resume-music"
    case audiobook = "com.robnets.arrify.resume-audiobook"
    case identify = "com.robnets.arrify.identify-song"
}

enum HomeScreenQuickActionContext {
    @TaskLocal static var delivery: UUID?
}

/// One process inbox serves cold and warm scene callbacks. It owns intent only;
/// the existing players still validate credentials, ownership and resume cursors.
@MainActor final class HomeScreenQuickActionInbox {
    static let shared = HomeScreenQuickActionInbox()
    typealias Executor = @MainActor (HomeScreenQuickAction, UUID) async -> Bool
    private final class Delivery {
        let item: UIApplicationShortcutItem
        let action: HomeScreenQuickAction
        let token = UUID()
        var authentication: UUID?
        var completions: [(Bool) -> Void] = []
        var result: Bool?
        init(_ item: UIApplicationShortcutItem, action: HomeScreenQuickAction, authentication: UUID?) {
            self.item = item; self.action = action; self.authentication = authentication
        }
        func finish(_ result: Bool) {
            guard self.result == nil else { return }
            self.result = result
            let callbacks = completions; completions.removeAll()
            callbacks.forEach { $0(result) }
        }
    }
    private var authentication: UUID?
    private var ready = false
    private var identificationReady = false
    private var restorationComplete = false
    private var executor: Executor?
    private var report: (@MainActor (String) -> Void)?
    private var pending: Delivery?
    private var active: Delivery?
    private var task: Task<Void, Never>?
    var hasPendingAction: Bool { pending != nil || active != nil }

    func bind(authentication: UUID, executor: @escaping Executor, report: @escaping @MainActor (String) -> Void) {
        if let current = self.authentication, current != authentication { cancel(); ready = false; identificationReady = false; restorationComplete = false }
        self.authentication = authentication; self.executor = executor; self.report = report
        if pending?.authentication == nil { pending?.authentication = authentication }
    }
    @discardableResult
    func receive(_ item: UIApplicationShortcutItem, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let action = HomeScreenQuickAction(rawValue: item.type) else { completion?(false); return false }
        // UIKit does not promise a fresh item object for each gesture. Only
        // coalesce overlapping callbacks; a later warm invocation is new intent.
        if let previous = [pending, active].compactMap({ $0 }).first(where: { $0.item === item }) {
            if let completion { previous.completions.append(completion) }
            return true
        }
        cancel()
        let delivery = Delivery(item, action: action, authentication: authentication)
        if let completion { delivery.completions.append(completion) }
        pending = delivery
        if restorationComplete, !ready {
            cancel(); report?(action == .identify ? "Sign in to identify and save songs." : "Sign in to resume your music or audiobook.")
        } else { drain() }
        return true
    }
    func restored(authentication: UUID, signedIn: Bool) {
        guard self.authentication == authentication else { return }
        ready = signedIn; identificationReady = signedIn; restorationComplete = true
        if signedIn { drain() }
        else {
            let requested = pending?.action ?? active?.action
            cancel()
            if let requested { report?(requested == .identify ? "Sign in to identify and save songs." : "Sign in to resume your music or audiobook.") }
        }
    }
    /// Identification needs locally restored identity, not music-cache or book
    /// warming. Music/book shortcuts retain their existing restoration fence.
    func canIdentify(authentication: UUID) {
        guard self.authentication == authentication else { return }
        identificationReady = true; drain()
    }
    func authenticationChanged(_ generation: UUID) {
        cancel(); authentication = generation; ready = false; identificationReady = false; restorationComplete = false
    }
    func userPlaybackIntent() {
        // The shortcut's own explicit Resume is the same intent. A subsequent
        // UI/system command runs outside this task-local delivery and wins.
        if HomeScreenQuickActionContext.delivery != nil { return }
        cancel()
    }
    func cancel() {
        task?.cancel(); task = nil
        pending?.finish(false); pending = nil
        active?.finish(false); active = nil
    }
    private func drain() {
        guard let authentication, let executor, let delivery = pending,
              delivery.authentication == authentication,
              ready || (delivery.action == .identify && identificationReady) else { return }
        pending = nil; active = delivery
        task = Task { [weak self] in
            let result = await HomeScreenQuickActionContext.$delivery.withValue(delivery.token) {
                await executor(delivery.action, authentication)
            }
            guard let self, self.active === delivery, !Task.isCancelled,
                  self.authentication == authentication else { return }
            delivery.finish(result); self.active = nil; self.task = nil
        }
    }
}

/// SwiftUI keeps ownership of its window; this delegate adds shortcut callbacks
/// only. The application delegate installs it solely for windowApplication.
@MainActor final class HomeScreenQuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { HomeScreenQuickActionInbox.shared.receive(item) }
    }
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem) async -> Bool {
        await withCheckedContinuation { completion in
            HomeScreenQuickActionInbox.shared.receive(shortcutItem) { completion.resume(returning: $0) }
        }
    }
}

/// The last book is independent of the music queue and account-scoped. Persist
/// only its opaque ID; cursor/edition/authorization remain in existing stores.
actor HomeScreenResumeHistory {
    private struct Record: Codable { let bookID: String }
    private let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "HomeScreenResumeHistory")) { self.directory = directory }
    private func file(_ scope: String) -> URL {
        let name = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
    func lastBook(scope: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file(scope)) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097), data.count <= 4096,
              let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.bookID.isEmpty, record.bookID.utf8.count <= 512 else { return nil }
        return record.bookID
    }
    func remove(scope: String) { try? FileManager.default.removeItem(at: file(scope)) }
    func installedBook(_ id: String, scope: String) {
        guard !scope.isEmpty, !id.isEmpty, id.utf8.count <= 512 else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var excluded = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            try JSONEncoder().encode(Record(bookID: id)).write(to: file(scope), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { /* Resume history must never interrupt playback. */ }
    }
}
