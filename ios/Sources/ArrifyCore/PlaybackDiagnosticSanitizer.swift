import Foundation

/// Closed event/field vocabulary for both new writes and old on-disk exports.
/// Never export arbitrary NSError descriptions, domains, URLs or interpolated strings.
public enum PlaybackDiagnosticSanitizer {
    private static let events = Set("""
    music-download-start music-download-ready music-download-failed downloaded-playback-start downloaded-playback-ready downloaded-playback-failed downloaded-sync-bootstrap downloaded-sync-conflict item-ended-premature
    cache-lookup cache-route-rescue auth-refresh-cancelled auth-refresh-deferred-network auth-refresh-deferred-server-or-storage auth-refresh-joined cached-resume cache-restored remote-controls-setup-failed remote-controls-fallback-selected
    seek-start seek-completed seek-progress-confirmed cache-requested-successor-finished cache-requested-successor-deferred playback-boundary search-tab-entered search-tab-left search-interface-appeared search-interface-disappeared search-keyboard-will-show search-keyboard-did-show search-keyboard-will-hide search-keyboard-did-hide
    audio-session-context audio-session-deactivation-start audio-session-deactivation-finish server-route-result prediction-subscription prediction-received prediction-summary cache-policy cache-coverage cache-deferred audio-session-active audio-session-inactive audio-session-resumption activation-start activation-finish command-queue-ready cache-bypassed cache-download-cancelled network-metrics network-path artwork-read-retry audio-interruption audiobook-audio-ready audiobook-begin-retry audiobook-item-event audiobook-local-connect-deferred audiobook-local-session-connected audiobook-prepare-failed audiobook-progress-confirmed audiobook-recovery audiobook-recovery-exhausted audiobook-resume-read-deferred audiobook-start audiobook-start-failed audiobook-start-ready audiobook-state-read-deferred audiobook-sync-deferred audiobook-sync-ready audiobook-tick audiobook-player-state audiobook-open-offline audiobook-open-stream auth-refresh-start auth-refresh-ready auth-refresh-failed auth-sign-in-required bookshelf-read-deferred cache-download-failed cache-download-ready cache-download-route-retry cache-download-start cached-transition catalog-page-resumed catalog-read-deferred command-ack command-failed command-finish command-send command-state-local command-state-ready command-state-start expanded-player-appeared expanded-player-disappeared foreground-reconcile item-ended item-failed item-not-ready item-readiness-timeout item-seek-timeout item-stalled keyboard-frame-change keyboard-hidden launch library-load-finish library-load-start media-services-lost media-services-reset metadata-ready metadata-start navigation-coalesced navigation-finish navigation-next-start navigation-previous-start navigation-sync-finish navigation-sync-start playback-progress-confirmed playback-tick player-state preparation-expired preparation-failed preparation-finish preparation-item-install preparation-item-ready preparation-manifest-ready preparation-manifest-start preparation-protection preparation-recovering preparation-seek-skipped-at-start preparation-start read-recovery-retry recording-enabled recovery-attempt-failed recovery-cancelled recovery-exhausted recovery-item-install recovery-item-ready recovery-manifest-ready recovery-manifest-start recovery-ready recovery-start route-change selection-command-finish selection-start track-ended track-transition monitor-start main-unresponsive main-recovered remote-controls-connect-failed remote-session-expired remote-verification-failed remote-command-finish remote-command-failed remote-push-token-changed remote-reconnect remote-control-start remote-control-confirmed remote-control-failed remote-audiobook-command-confirmed remote-audiobook-command-unconfirmed remote-audiobook-control-disconnected
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let numeric = Set("attempt files bytes ms seconds position target duration engine status time code rate part item-position item-duration expected-duration pending queue-ms play-ms metadata-ms build reason op request dns-ms connect-ms tls-ms response-ms transfer-ms transferred underlying-code buffered-seconds http check".split(separator: " ").map(String.init))
    private static let booleans = Set("landed playing completed connected degraded empty local requested preparing recovering cancelled more cached newer-local granted resume previous-airplay current-airplay reused expensive constrained multipath cellular keep-up airplay access-log resumed".split(separator: " ").map(String.init))
    private static let choices: [String: Set<String>] = [
        "remote-stage": Set(RemoteDiagnosticRing.Stage.allCases.map(\.rawValue)),
        "failure-kind": Set(RemoteDiagnosticRing.Failure.allCases.map(\.rawValue)),
        "context": ["true", "false"],
        "interruption": ["true", "false", "unknown"],
        "outcome": ["success", "failed"],
        "transport": ["h1", "h2", "h3", "unknown"],
        "policy": ["none", "handover", "interactive", "off", "baseline", "fill", "preparing", "degraded", "cooldown", "restricted"],
        "confidence": ["low", "medium", "high"], "impact": ["low", "medium", "high"],
        "state": ["started", "stopped", "unsupported", "unavailable"],
        "waiting": ["none", "buffer", "evaluating", "no-item", "other"],
        "source": ["local", "server", "api", "artwork", "cache", "app", "system", "unknown"], "identity": ["reused"],
        "domain": ["AVFoundationErrorDomain", "NSURLErrorDomain", "NSOSStatusErrorDomain", "NSCocoaErrorDomain", "unknown"],
        "underlying-domain": ["AVFoundationErrorDomain", "NSURLErrorDomain", "NSOSStatusErrorDomain", "NSCocoaErrorDomain", "unknown"],
        "interface": ["wifi", "cellular", "wired", "other", "unavailable"],
        "kind": ["http", "invalid-response", "invalid-endpoint", "authentication", "local", "transport", "music", "audiobook", "failed-to-end", "stalled", "ended", "detail", "tracks", "albums", "artists", "playlists", "channels", "moods"],
        "stage": ["collection", "selection", "storage", "routing", "request", "transfer", "publication", "verification", "probe", "response", "deferred", "transport", "media-retry", "stale", "metadata", "ownership", "manifest", "preparation", "local", "server", "local-check", "resume-read", "local-open", "progress", "begin", "stream-open"],
        "reason": ["source-changed", "space", "ready", "not-cached", "quality-changed", "revision-changed", "file-missing", "size-mismatch", "bypassed", "evicted-budget", "invalidated", "metadata-missing", "transport", "none", "transfer-failure", "network", "authorization", "unavailable", "cancelled", "unknown", "unexpected-local-pause", "no-progress", "timeout", "server", "source", "conflict", "playback-failure", "window-changed", "priority", "reset", "storage", "authentication", "invalid-response", "progress-pending", "edition-changed", "media", "readiness-timeout", "item-failed", "item-not-ready", "item-replaced", "progress-timeout", "premature-end", "seek-timeout", "seek-failed", "manifest-unavailable", "manifest-exhausted", "preparation-timeout", "cooldown", "identity", "other"],
        "purpose": ["recovery", "recovery-manifest", "preparation", "next", "next-miss"],
        "scene": ["active", "inactive", "background"],
        "player-presented": ["true", "false"], "queue-presented": ["true", "false"],
        "artwork-presented": ["true", "false"], "search-focused": ["true", "false"]
    ]
    private static func field(_ value: Substring) -> String? {
        let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let key = String(parts[0]), raw = String(parts[1])
        if choices[key]?.contains(raw) == true { return String(value) }
        if booleans.contains(key), raw == "true" || raw == "false" { return String(value) }
        if numeric.contains(key), let number = Double(raw), number.isFinite, abs(number) <= 1e16 { return "\(key)=\(raw)" }
        if key == "reason", raw.hasPrefix("http-"), let status = Int(raw.dropFirst(5)), (100...599).contains(status) { return "reason=http-\(status)" }
        if key == "reason", raw.hasPrefix("network-"), let code = Int(raw.dropFirst(8)), (-99999...99999).contains(code) { return "reason=network-\(code)" }
        return nil
    }
    public static func event(_ raw: String) -> String? {
        guard raw.utf8.count <= 4096, !raw.contains("\n"), !raw.contains("\r") else { return nil }
        let pieces = raw.split(separator: " ")
        guard let first = pieces.first else { return nil }
        if pieces.count == 1, let standalone = field(first), choices[String(first.split(separator: "=")[0])] != nil { return standalone }
        guard events.contains(String(first)) else { return nil }
        let flags: Set<String> = ["began", "ended", "confirmed", "awaiting-server-confirmation", "local", "sync-deferred", "acknowledged", "rejected", "superseded", "tail-changed"]
        return ([String(first)] + pieces.dropFirst().prefix(24).compactMap { flags.contains(String($0)) ? String($0) : field($0) }).joined(separator: " ")
    }
    public static func exportedLine(_ raw: Substring, now: Double? = nil) -> String? {
        let parts = raw.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let timestamp = Double(parts[0]), timestamp.isFinite, timestamp >= 0,
              let safe = event(String(parts[1])) else { return nil }
        if let now, timestamp < now - 7 * 86400 || timestamp > now + 300 { return nil }
        return "\(parts[0]) \(safe)\n"
    }
}
