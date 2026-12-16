import AppIntents
import Foundation
import ArrifyCore

enum SiriPlaybackContext {
    @TaskLocal static var delivery: UUID?
}

enum SiriTransport: String, AppEnum {
    case pause, nextSong, previousSong, forward, back
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playback action"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .pause: "Pause", .nextSong: "Next song", .previousSong: "Previous song",
        .forward: "Skip forward", .back: "Skip back"
    ]
}
enum SiriSleepDuration: String, AppEnum {
    case thirty = "30", hour = "60", ninety = "90", twoHours = "120", twoAndHalf = "150", threeHours = "180",
         fourHours = "240", fiveHours = "300", sixHours = "360", end
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Sleep timer duration"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .thirty: "30 minutes", .hour: "1 hour", .ninety: "1.5 hours", .twoHours: "2 hours",
        .twoAndHalf: "2.5 hours", .threeHours: "3 hours", .fourHours: "4 hours", .fiveHours: "5 hours",
        .sixHours: "6 hours", .end: "End of song or chapter"
    ]
    var minutes: Int { Int(rawValue) ?? 0 }
}
enum SiriNarrationSpeed: String, AppEnum {
    case half = "0.5", threeQuarters = "0.75", normal = "1", oneAndQuarter = "1.25", oneAndHalf = "1.5",
         oneAndThreeQuarters = "1.75", double = "2", twoAndHalf = "2.5", triple = "3"
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Narration speed"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .half: "0.5 times", .threeQuarters: "0.75 times", .normal: "1 times", .oneAndQuarter: "1.25 times",
        .oneAndHalf: "1.5 times", .oneAndThreeQuarters: "1.75 times", .double: "2 times",
        .twoAndHalf: "2.5 times", .triple: "3 times"
    ]
    var value: Double { Double(rawValue) ?? 1 }
}
enum SiriPlaybackRequest: Equatable, Sendable {
    case resumeMusic, resumeAudiobook, transport(SiriTransport), sleep(SiriSleepDuration), cancelSleep, speed(SiriNarrationSpeed), bookmark
    case playNamed(SiriContentReference, shuffle: Bool = false)
}
enum SiriPlaybackError: LocalizedError {
    case signIn, chooseMedia, localPlayback, bookOnly, musicOnly, reviewBook, playbackUnavailable, bookmarkUnavailable
    var errorDescription: String? {
        switch self {
        case .signIn: "Open Arrify and sign in first."
        case .chooseMedia: "Open Arrify and choose the music or audiobook you want to resume."
        case .localPlayback: "Start playback on this device in Arrify first."
        case .bookOnly: "Open an audiobook in Arrify first."
        case .musicOnly: "Use skip forward or skip back while listening to an audiobook."
        case .reviewBook: "Open Arrify to review your audiobook's saved place."
        case .playbackUnavailable: "Arrify could not change songs. Open the player to retry."
        case .bookmarkUnavailable: "Connect to your server to save this bookmark."
        }
    }
}

struct ResumeMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume music"
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.resumeMusic); return .result()
    }
}
struct ResumeAudiobookIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume audiobook"
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.resumeAudiobook); return .result()
    }
}
struct ControlArrifyPlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Control playback"
    @Parameter(title: "Action") var action: SiriTransport
    static var parameterSummary: some ParameterSummary { Summary("\(\.$action)") }
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.transport(action)); return .result()
    }
}
struct SetArrifySleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set sleep timer"
    @Parameter(title: "Duration") var duration: SiriSleepDuration
    static var parameterSummary: some ParameterSummary { Summary("Set a \(\.$duration) sleep timer") }
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.sleep(duration)); return .result()
    }
}
struct CancelArrifySleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Cancel sleep timer"
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.cancelSleep); return .result()
    }
}
struct SetArrifyNarrationSpeedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set narration speed"
    @Parameter(title: "Speed") var speed: SiriNarrationSpeed
    static var parameterSummary: some ParameterSummary { Summary("Set narration speed to \(\.$speed)") }
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.speed(speed)); return .result()
    }
}
struct BookmarkArrifyAudiobookIntent: AppIntent {
    static let title: LocalizedStringResource = "Bookmark audiobook"
    @MainActor func perform() async throws -> some IntentResult {
        try await AppRuntime.model.performSiri(.bookmark); return .result()
    }
}
struct ArrifyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayNamedContentIntent(),
                    phrases: ["Play \(\.$content) in \(.applicationName)", "Listen to \(\.$content) in \(.applicationName)"],
                    shortTitle: "Play from library", systemImageName: "play.circle")
        AppShortcut(intent: ResumeMusicIntent(),
                    phrases: ["Resume music in \(.applicationName)", "Play my music in \(.applicationName)"],
                    shortTitle: "Resume music", systemImageName: "music.note")
        AppShortcut(intent: ResumeAudiobookIntent(),
                    phrases: ["Resume my audiobook in \(.applicationName)", "Continue my book in \(.applicationName)"],
                    shortTitle: "Resume audiobook", systemImageName: "book.closed")
        AppShortcut(intent: ControlArrifyPlaybackIntent(),
                    phrases: ["\(\.$action) in \(.applicationName)"],
                    shortTitle: "Playback controls", systemImageName: "playpause")
        AppShortcut(intent: SetArrifySleepTimerIntent(),
                    phrases: ["Set a \(\.$duration) sleep timer in \(.applicationName)", "Set sleep timer to \(\.$duration) in \(.applicationName)"],
                    shortTitle: "Set sleep timer", systemImageName: "moon.zzz")
        AppShortcut(intent: CancelArrifySleepTimerIntent(),
                    phrases: ["Cancel the sleep timer in \(.applicationName)"],
                    shortTitle: "Cancel sleep timer", systemImageName: "moon")
        AppShortcut(intent: SetArrifyNarrationSpeedIntent(),
                    phrases: ["Set narration speed to \(\.$speed) in \(.applicationName)"],
                    shortTitle: "Narration speed", systemImageName: "speedometer")
        AppShortcut(intent: BookmarkArrifyAudiobookIntent(),
                    phrases: ["Save a bookmark in \(.applicationName)", "Bookmark my audiobook in \(.applicationName)"],
                    shortTitle: "Bookmark audiobook", systemImageName: "bookmark")
    }
}
