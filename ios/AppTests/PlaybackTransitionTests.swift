import XCTest
import UIKit
import ArrifyCore
import Network
import CryptoKit
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
@testable import Arrify

/// Existing transition tests synthesize EOF to avoid waiting three minutes per
/// song. Put the real item at a valid end position before sending that event.
@MainActor func postNaturalMusicEnd(_ coordinator: PlaybackCoordinator, item: AVPlayerItem?) async throws {
    let item = try XCTUnwrap(item)
    let duration = item.duration.seconds
    if coordinator.player.currentItem === item, duration.isFinite, duration > 0 {
        coordinator.player.pause()
        let completed = await coordinator.player.seek(to: CMTime(seconds: max(0, duration - 1), preferredTimescale: 600),
                                                      toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(completed)
        XCTAssertGreaterThanOrEqual(item.currentTime().seconds, max(0, duration - 2))
    }
    NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
}

final class PlaybackTransitionTests: XCTestCase {
    func testMusicEndValidationPreservesToleranceAndUnknownDurationBehavior() {
        XCTAssertTrue(MusicEndValidation.isPremature(position: 24, duration: 187.008))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 178.155, duration: 178.991))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 185, duration: 187))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 187, duration: 187))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 0.5, duration: 1))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 24, duration: .nan))
        XCTAssertFalse(MusicEndValidation.isPremature(position: .nan, duration: 187))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 24, duration: .infinity))
        XCTAssertFalse(MusicEndValidation.isPremature(position: 0, duration: 0))
    }

    @MainActor func testPrematureEndDuringRecoveryKeepsSongCursorAndSleepTimer() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop(); Task { await transport.releaseMedia() } }
        let original = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        await player.player.seek(to: CMTime(seconds: 24, preferredTimescale: 600))
        player.setSleepTimer(.endOfSong)
        player.cache.invalidate(1)
        await transport.delayMedia()
        player.recoverServerRoute()
        for _ in 0..<200 { if await transport.mediaWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.mediaWaiting
        XCTAssertTrue(waiting)
        XCTAssertTrue(player.recovering)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: original)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertTrue(player.player.currentItem === original)
        XCTAssertTrue(player.recovering, "Early EOF cannot cancel the active recovery")
        XCTAssertTrue(player.sleepTimer.isActive, "An incomplete song cannot consume its sleep timer")
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
        await transport.releaseMedia()
        for _ in 0..<1000 where player.recovering || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.recovering)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 24)
        XCTAssertTrue(player.sleepTimer.isActive)
    }

    @MainActor func testPrematureEndStartsRecoveryWithoutAdvancingCachedSuccessor() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        player.player.pause()
        await player.player.seek(to: CMTime(seconds: 24, preferredTimescale: 600))
        let original = try XCTUnwrap(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: player.player.currentItem)
        for _ in 0..<1000 where player.player.currentItem === original { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.player.currentItem === original, "Premature EOF must start same-song recovery")
        for _ in 0..<1000 where !player.playbackProgressConfirmed || player.recovering { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 24)
    }
    @MainActor func permanentDownloads(_ playback: PlaybackCoordinator) async throws -> (MusicDownloads, MusicDownloadCollection, URL) {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let scopeValue = await playback.api.musicCacheScope(), scope = try XCTUnwrap(scopeValue)
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = base.appending(path: digest), files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority())
        _ = try await files.load()
        let bytes = UITestAudiobookAudio.data(seconds: 180)
        let songs = try (1...4).map { id in
            let track = try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "title": "Saved song \(id)", "artist": "Artist", "album": "Offline album"] as [String: Any]))
            return DownloadedSong(track: track, sourceRevision: String(repeating: "a", count: 64),
                                  sizeBytes: Int64(bytes.count), mimeType: "audio/wav", durationSeconds: 180)
        }
        let source = LibrarySource(kind: "albums", id: "offline-fixture")
        let collection = MusicDownloadCollection(id: MusicDownloads.key(source), source: source,
            item: LibraryEntry(id: source.id, kind: "albums", name: "Offline album", trackCount: 4), revision: "fixture", songs: songs)
        try await files.save(collection)
        for song in songs {
            let temporary = root.appending(path: "staging/" + UUID().uuidString + ".tmp")
            try bytes.write(to: temporary); _ = try await files.publish(temporary, song: song)
        }
        let downloads = MusicDownloads(api: playback.api, root: base, configuration: { _ in .ephemeral })
        await downloads.configure(); playback.musicDownloads = downloads
        return (downloads, collection, base)
    }

    @MainActor func testDownloadPresentationKeepsSavedFilesReadyAcrossPausePriorityAndAutomaticRetry() async throws {
        let (player, transport) = try await fixture()
        let (downloads, saved, base) = try await permanentDownloads(player)
        defer { player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: base) }
        let priority = UUID()
        downloads.setExplicitPlaybackPriority(priority, enabled: true)
        XCTAssertEqual(downloads.status(saved).phase, .downloaded, "Playback priority does not relabel completed files")
        downloads.clear()
        let scopeValue = await player.api.musicCacheScope(), scope = try XCTUnwrap(scopeValue)
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let files = MusicDownloadFiles(root: base.appending(path: digest), authority: MusicDownloadAuthority())
        _ = try await files.load()
        let track = try JSONDecoder().decode(Track.self, from: Data(#"{"id":55,"title":"Pending song","artist":"Artist","album":"Offline album"}"#.utf8))
        let pending = DownloadedSong(track: track, sourceRevision: String(repeating: "a", count: 64), sizeBytes: 1000000, mimeType: "audio/mpeg")
        let partial = MusicDownloadCollection(id: saved.id, source: saved.source, item: saved.item,
            revision: saved.revision, songs: saved.songs + [pending])
        try await files.save(partial)
        await transport.setNetworkUnavailable(true)
        await downloads.configure()
        downloads.setExplicitPlaybackPriority(priority, enabled: true)
        XCTAssertEqual(downloads.status(partial).phase, .waitingForPlayback)
        XCTAssertEqual(downloads.status(partial).ready, 4)
        await downloads.pause(partial.id, paused: true)
        XCTAssertEqual(downloads.status(try XCTUnwrap(downloads.collections[partial.id])).phase, .paused)
        downloads.setExplicitPlaybackPriority(priority, enabled: false)
        await downloads.pause(partial.id, paused: false)
        for _ in 0..<200 where downloads.errors[pending.key] == nil { try await Task.sleep(for: .milliseconds(100)) }
        let retrying = downloads.status(try XCTUnwrap(downloads.collections[partial.id]))
        XCTAssertEqual(retrying.phase, .retrying)
        XCTAssertFalse(retrying.needsResume, "Automatic retry is not a user-paused download")
        XCTAssertEqual(retrying.ready, 4)
        XCTAssertGreaterThan(retrying.fraction, 0)
        XCTAssertLessThan(retrying.fraction, 1)
        for song in saved.songs { XCTAssertNotNil(downloads.file(song)) }
    }

    @MainActor func testPermanentDownloadsPlayAndSkipMoreThanTwiceWithAllNetworkingBlocked() async throws {
        let (player, transport) = try await fixture()
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer { player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root) }
        await transport.setNetworkUnavailable(true)
        await player.playDownloaded(collection)
        for id in 1...4 {
            if id > 1 { await player.send("next") }
            for _ in 0..<200 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.currentTrackID, id)
            XCTAssertTrue(player.isPlaying)
            XCTAssertFalse(player.playbackFailed)
            XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, downloads.file(collection.songs[id - 1]))
        }
        let sent = await transport.nextRequests
        XCTAssertEqual(sent, 0, "Offline downloaded skips are local queue operations")
    }

    @MainActor func testDownloadedYearRefreshResumesCursorWithoutChangingOfflineQueueIdentity() async throws {
        let (player, transport) = try await fixture()
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer { player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root) }
        let queue = try DownloadedMusicQueue(collection: collection, readySongs: collection.songs,
                                             startingKey: collection.songs[1].key)
        downloads.rememberPlayback(queue, position: 42, version: 1)
        let songs = collection.songs.map { song in
            var track = song.track; track.releaseYear = 1985
            return DownloadedSong(track: track, sourceRevision: song.sourceRevision,
                sizeBytes: song.sizeBytes, mimeType: song.mimeType, durationSeconds: song.durationSeconds)
        }
        let refreshed = MusicDownloadCollection(id: collection.id, source: collection.source, item: collection.item,
            revision: collection.revision, songs: songs, savedAt: collection.savedAt)
        await transport.setNetworkUnavailable(true)
        await player.playDownloaded(refreshed)
        for _ in 0..<200 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying); XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual(player.currentTrackID, 2)
        XCTAssertGreaterThan(player.position, 41.5)
        XCTAssertEqual(player.track?.playbackTitle, "Saved song 2 (1985)")
        XCTAssertEqual(player.downloadedQueue?.id, queue.id)
        XCTAssertEqual(player.downloadedQueue?.occurrence, queue.occurrence)
        XCTAssertEqual(downloads.savedPlayback?.queue.current?.track.releaseYear, 1985)
        XCTAssertGreaterThan(downloads.savedPlayback?.position ?? 0, 41.5)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, downloads.file(songs[1]))
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 0)
    }

    @MainActor func testPermanentDownloadInterruptionAndUserPauseCannotBeOverriddenByResumeAdvice() async throws {
        let (player, transport) = try await fixture(audioLifecycle: .legacy)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer { player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root) }
        await transport.setNetworkUnavailable(true)
        await player.playDownloaded(collection)
        let item = try XCTUnwrap(player.player.currentItem)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        for _ in 0..<100 where player.showsPauseControl { await Task.yield() }
        await player.send("pause")
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertEqual(player.player.rate, 0); XCTAssertFalse(player.showsPauseControl)
        await player.send("resume")
        for _ in 0..<200 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentTrackID, 1)
    }
    @MainActor func testOnlyLatestQueuedTrackSelectionIsSent() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releasePoll(); await transport.releaseStateRequests(); await transport.releaseCommittedSelection() } }
        requireUncachedSelectionTargets([1, 2, 3], player: player)
        await transport.delayPoll()
        let first = Task { await player.play(source: LibrarySource(kind: "favorites", id: "liked"), trackId: 1) }
        for _ in 0..<200 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let blocked = await transport.pollWaiting
        XCTAssertTrue(blocked)
        let second = Task { await player.play(source: LibrarySource(kind: "favorites", id: "liked"), trackId: 2) }
        for _ in 0..<100 where player.selectingTrackID != 2 { await Task.yield() }
        let latest = Task { await player.play(source: LibrarySource(kind: "favorites", id: "liked"), trackId: 3) }
        for _ in 0..<100 where player.selectingTrackID != 3 { await Task.yield() }
        await transport.releasePoll()
        await first.value; await second.value; await latest.value
        let selections = await transport.selectedTracks
        XCTAssertEqual(selections, [3], "Superseded selections must not mutate the server queue")
        XCTAssertEqual(player.state?.currentTrackId, 3)
    }

    @MainActor func testPauseRevokesSelectionWaitingForState() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releasePoll(); await transport.releaseStateRequests(); await transport.releaseCommittedSelection() } }
        requireUncachedSelectionTargets([2], player: player)
        await transport.delayPoll()
        let selection = Task { await player.play(source: LibrarySource(kind: "favorites", id: "liked"), trackId: 2) }
        for _ in 0..<200 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await player.send("pause")
        await transport.releasePoll(); await selection.value
        for _ in 0..<100 where player.state?.playing == true { try await Task.sleep(for: .milliseconds(10)) }
        let selections = await transport.selectedTracks
        XCTAssertTrue(selections.isEmpty)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testDuplicateEndFromRetiredItemCannotAdvanceAgain() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop() }
        await transport.allowTransitionsImmediately()
        let retired = try XCTUnwrap(player.player.currentItem)
        try await postNaturalMusicEnd(player, item: retired)
        for _ in 0..<200 { if await transport.nextCommits == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<3 { try await postNaturalMusicEnd(player, item: retired) }
        await player.reconcile()
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(player.state?.currentTrackId, 2)
    }

    @MainActor func testInactiveReconciliationDoesNotAcquirePreparationAssertions() async throws {
        let assertions = RecordingBackgroundTasks()
        let (player, _) = try await fixture(cachedNext: true, backgroundTasks: assertions)
        player.stop()
        let before = assertions.expirations.count
        await player.reconcile(report: false)
        await player.reconcile(report: false)
        XCTAssertEqual(assertions.expirations.count, before)
        player.stop()
    }

    @MainActor func testCacheInvalidationRetainsInstalledFileUntilReleased() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        let file = try XCTUnwrap((item.asset as? AVURLAsset)?.url)
        player.cache.protect([file])
        player.cache.invalidate(1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        player.player.removeAllItems()
        player.cache.protect([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    @MainActor func testSilentAudioFixturesHaveFinalizedNativeFrameCounts() throws {
        for seconds in [0.5,1.0,180.0] {
            let url = try UITestAudiobookAudio.make(seconds:seconds)
            defer { try? FileManager.default.removeItem(at:url) }
            try autoreleasepool {
                let reader = try AVAudioFile(forReading:url)
                XCTAssertEqual(reader.length,AVAudioFramePosition(seconds*8000))
                XCTAssertEqual(reader.fileFormat.sampleRate,8000)
                XCTAssertEqual(reader.fileFormat.channelCount,1)
            }
        }
    }
    @MainActor func testTimelineReplacesPreviousItemClockWithCurrentItemTimeAndLength() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        player.position = 203
        player.duration = 196
        XCTAssertTrue(player.updatePlaybackTimeline())
        XCTAssertEqual(player.position, item.currentTime().seconds, accuracy: 0.2)
        XCTAssertEqual(player.duration, item.duration.seconds, accuracy: 0.01)
        XCTAssertLessThan(player.position, 30)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.player.currentItem === item)
    }

    @MainActor func testPlayingBeyondEstimatedDurationDoesNotClaimCompletionOrAdvance() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let item = player.player.currentItem
        let track = player.state?.currentTrackId
        player.position = 203
        player.duration = 196
        XCTAssertNil(player.timeline.remaining)
        XCTAssertNil(player.timeline.duration)
        XCTAssertEqual(player.progress, 0)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertEqual(player.state?.currentTrackId, track)
    }

    @MainActor func testAudiobookHandoffPreservesSystemMetadataAndCachedMusicSuccessors() async throws {
        let (player, _) = try await fixture(cachedNext:true)
        defer { player.stop() }
        let queued = player.player.items().count
        player.suspendForAudiobook()
        let audiobookControls=PlayerSystemSession(player:AVPlayer())
        audiobookControls.publish([MPMediaItemPropertyTitle:"Audiobook fixture"],playing:false)
        await player.reconcile(report:false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(audiobookControls.info?[MPMediaItemPropertyTitle] as? String,"Audiobook fixture")
        XCTAssertEqual(player.player.items().count,queued)
        await player.send("resume")
        for _ in 0..<100 where !player.isPlaying { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.systemSession.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1,
                       "Returning from a book must republish the actual playing music rate")
        let started = ProcessInfo.processInfo.systemUptime
        await player.send("next")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-started,0.5)
        XCTAssertEqual(player.state?.currentTrackId,2)
    }
    @MainActor func testCurrentOnlyStartupRestoresCachedNextMetadataWithoutPrefetchDownloads() async throws {
        let probe = StartupCacheProbe()
        let (player, transport) = try await fixture(cachedNext: true, downloadProbe: probe,
            currentOnlyStartup: true, restrictDownloadsAfterWarmup: true, holdFutureManifest: true)
        defer { player.stop() }
        for _ in 0..<250 {
            if await transport.futureManifestWaiting, player.player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let futureWaiting = await transport.futureManifestWaiting
        XCTAssertTrue(futureWaiting, "Future metadata must be held while actual current audio progresses")
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05)
        XCTAssertEqual(player.player.items().count, 1)
        await transport.releaseFutureManifest()
        for _ in 0..<250 where player.player.items().count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(player.player.items().count, 2)
        let hints = await transport.currentOnlyHints
        XCTAssertEqual(Array(hints.prefix(3)), [false, true, false], "Warm files, current-only startup, then post-progress future metadata")
        XCTAssertFalse(player.cache.plan.allowDownloads)
        let downloadsBefore = await probe.calls
        XCTAssertEqual(downloadsBefore, 2)
        let cachedNext = player.player.items()[1]
        let returned = expectation(description: "Cached Next returns before its server acknowledgment")
        let skip = Task { await player.send("next"); returned.fulfill() }
        await fulfillment(of: [returned], timeout: 2)
        for _ in 0..<250 {
            if await transport.nextWaiting, player.state?.currentTrackId == 2,
               player.player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waitingForAcknowledgment = await transport.nextWaiting
        XCTAssertTrue(waitingForAcknowledgment)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === cachedNext)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05, "Local audio must advance while reconciliation is still held")
        await transport.releaseNext()
        await skip.value
        for _ in 0..<250 { if await transport.nextCommits == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let committed = await transport.nextCommits
        XCTAssertEqual(committed, 1)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === cachedNext)
        let nextCommands = await transport.nextRequests, downloadsAfter = await probe.calls
        XCTAssertEqual(nextCommands, 1, "One asynchronous reconciliation is required; it must not gate local playback")
        XCTAssertEqual(downloadsAfter, downloadsBefore, "Metadata refresh cannot enable restricted prefetch")
    }

    override func setUp() {
        super.setUp()
        executionTimeAllowance = 60
    }

    @MainActor func fixtureTrack(_ id: Int, player: PlaybackCoordinator, transport: CallResumeTransitionTransport) async throws -> Track {
        do {
            let track = try await player.api.track(id)
            XCTAssertEqual(track.id, id, "Fixture metadata must describe the requested asset")
            return track
        } catch {
            let requests = await transport.metadataRequestIds, responses = await transport.metadataResponseIds
            let value = error as NSError
            XCTFail("FIXTURE_METADATA_BOUNDARY target=\(id) request=\(requests.contains(id)) response=\(responses.contains(id)) cancelled=\(Task.isCancelled) domain=\(value.domain) code=\(value.code)")
            throw error
        }
    }

    @MainActor func requireUncachedSelectionTargets(_ ids: [Int], player: PlaybackCoordinator) {
        player.cache.configure(PredictiveCachePlan(mode: .restricted, allowDownloads: false), cellular: false)
        for id in ids {
            player.cache.invalidate(id)
            XCTAssertNil(player.cache.completedMedia(id), "This regression must exercise an uncached selection")
        }
    }

    @MainActor func fixture(cachedNext: Bool = false, windowSize: Int = 2, queueSize: Int? = nil, extendedCache: Bool = false, preloadCachedAssets: Bool = false, downloadProbe: StartupCacheProbe? = nil, makePlayerItem: ((URL) -> AVPlayerItem)? = nil, onHistoryRecorded: (@MainActor () -> Void)? = nil, audioSession: any PlaybackAudioSession = UITestAudioSession(), backgroundTasks: any PlaybackBackgroundTasks = SystemPlaybackBackgroundTasks(), audioLifecycle: AudioSessionLifecycleObservation.Mode = .automatic, currentOnlyStartup: Bool = false, restrictDownloadsAfterWarmup: Bool = false, holdFutureManifest: Bool = false, source: LibrarySource? = nil, musicCacheDirectory: URL? = nil, monitorNetwork: Bool = true, onNetworkInvalidation: (@Sendable () async -> Void)? = nil) async throws -> (PlaybackCoordinator, CallResumeTransitionTransport) {
        let transport = CallResumeTransitionTransport()
        if currentOnlyStartup { await transport.honorCurrentOnlyStartup() }
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        // Real local silent audio keeps AVQueuePlayer deterministic and offline.
        let bytes = UITestAudiobookAudio.data(seconds:180)
        await transport.setSize(bytes.count)
        await transport.setWindowSize(queueSize ?? windowSize)
        if queueSize != nil { await transport.useRollingWindow() }
        if extendedCache { await transport.useExtendedManifest() }
        let persistence = musicCacheDirectory.map { MusicCachePersistence(root: $0) } ?? MusicCachePersistence()
        let cache = AudioCache(download: { url in
            if let downloadProbe { return try await downloadProbe.download(url, bytes: bytes) }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try bytes.write(to: target)
            return (target, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, persistence: persistence)
        if musicCacheDirectory != nil {
            let scope = await api.musicCacheScope()
            _ = await cache.restorePersistence(scope: try XCTUnwrap(scope))
        }
        if extendedCache { cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false) }
        var initialItem: AVPlayerItem?, arranging = true
        var preparedAssets: [URL: AVURLAsset] = [:]
        let streamingFixtureFiles = FixtureStreamingMediaFiles()
        var requestedNonlocalAsset = false
        let coordinator = PlaybackCoordinator(api: api, audioSession: audioSession, cache: cache, backgroundTasks: backgroundTasks, audioLifecycle: audioLifecycle, makePlayerItem: { url in
            if arranging && !url.isFileURL { requestedNonlocalAsset = true }
            let item: AVPlayerItem
            if let asset = preparedAssets[url] { item = AVPlayerItem(asset: asset) }
            else if let makePlayerItem { item = makePlayerItem(url) }
            else if !arranging, !url.isFileURL, let id = Int(url.lastPathComponent), let file = streamingFixtureFiles.file(for: id) {
                // Exercise uncached URL selection with real media progress,
                // without a new speculative cache fill inside the Play ACK.
                item = AVPlayerItem(url: file)
            } else { item = AVPlayerItem(url: url) }
            if arranging, initialItem == nil { initialItem = item }
            return item
        }, monitorNetwork: monitorNetwork, invalidateNetwork: {
            await onNetworkInvalidation?()
            await api.networkChanged()
        })
        var fixtureReady = false
        defer { if !fixtureReady { coordinator.stop() } }
        coordinator.onHistoryRecorded = onHistoryRecorded
        await transport.setOwner(coordinator.deviceId)
        if let source { await transport.setContext(source, playing: true) }
        let manifest = try await api.manifest(deviceId: coordinator.deviceId, epoch: 1, profile: "original", windowCount: extendedCache ? 64 : 4)
        await cache.fill(manifest, api: api)
        for id in 1...(queueSize ?? windowSize) { try streamingFixtureFiles.add(id, bytes: bytes) }
        let assetPreparationStarted = ProcessInfo.processInfo.systemUptime
        for media in manifest.items {
            let file = try XCTUnwrap(cache.file(for:media))
            let frames = try autoreleasepool { try AVAudioFile(forReading:file).length }
            XCTAssertEqual(frames,AVAudioFramePosition(8000*180))
            if preloadCachedAssets {
                // This opt-in fixture measures already-cached navigation, not
                // cold AVFoundation asset parsing under simulator contention.
                // Keep real assets/items and all media-progress assertions.
                let asset = AVURLAsset(url: file)
                let (playable, duration) = try await asset.load(.isPlayable, .duration)
                XCTAssertTrue(playable)
                XCTAssertEqual(duration.seconds, 180, accuracy: 0.01)
                preparedAssets[file] = asset
            }
        }
        if preloadCachedAssets {
            print("FIXTURE_ASSET_PRELOAD count=\(preparedAssets.count) milliseconds=\((ProcessInfo.processInfo.systemUptime - assetPreparationStarted) * 1000)")
        }
        if holdFutureManifest { await transport.holdFutureManifest() }
        await coordinator.send("resume")
        let startupWindowSize = holdFutureManifest ? 1 : windowSize
        for _ in 0..<500 where coordinator.player.items().count < startupWindowSize || !coordinator.isPlaying {
            if coordinator.playbackFailed || requestedNonlocalAsset { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !requestedNonlocalAsset, coordinator.player.items().count == startupWindowSize, coordinator.isPlaying else {
            let item = coordinator.player.currentItem ?? initialItem
            let error = item?.error as NSError?
            let detail = "Fixture failed to play: \(error?.domain ?? "none") / \(error?.code ?? 0), status=\(item?.status.rawValue ?? -1), duration=\(item?.duration.seconds ?? -1), queue=\(coordinator.player.items().count), control=\(coordinator.player.timeControlStatus.rawValue), nonlocal=\(requestedNonlocalAsset), \(coordinator.message ?? "no message")"
            XCTFail(detail)
            throw NSError(domain: "PlaybackFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        if restrictDownloadsAfterWarmup {
            cache.configure(PredictiveCachePlan(mode: .restricted, allowDownloads: false), cellular: false)
        }
        arranging = false; initialItem = nil
        // Existing network-path regressions exercise an unverified successor.
        // Cached continuity is covered separately with cachedNext: true.
        if !cachedNext {
            let queuedURL = (coordinator.player.items()[1].asset as? AVURLAsset)?.url
            cache.invalidate(2)
            // Exercise server-confirmed navigation without invalidating the audio
            // already queued in AVPlayer. AVPlayer may open that file lazily.
            if let queuedURL {
                XCTAssertTrue(FileManager.default.fileExists(atPath: queuedURL.path), "Invalidation must retain an installed protected file")
            }
            // The item provider supplies the same real WAV for the uncached
            // URL. Cache membership remains absent throughout the command.
        }
        fixtureReady = true
        return (coordinator, transport)
    }

    @MainActor func testCachedEndAdvancesBeforeAcknowledgementAndDelayedPollCannotRewind() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let first = try XCTUnwrap(player.player.currentItem)
        let next = player.player.items()[1]
        await transport.failTransitions(true)
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<100 where player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === next)
        await player.reconcile()
        XCTAssertEqual(player.state?.currentTrackId, 2, "Offline reconciliation must not restore the ended song")
        for _ in 0..<100 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
    }

    @MainActor func testNextRecoversTransientManifestFailureWithoutPreparationError() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.allowTransitionsImmediately()
        await transport.failOneNextManifest()
        await player.send("next")
        for _ in 0..<400 where player.state?.currentTrackId != 2 || !player.isPlaying || player.busy {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertNil(player.message)
        let recovered = await transport.transientManifestFailures
        XCTAssertEqual(recovered, 1)
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 1, "Recover the preparation read without replaying Next")
    }
    @MainActor func testCachedManualSkipIsImmediateAndPauseWinsWhileOffline() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        await transport.failTransitions(true)
        let next = player.player.items()[1]
        let start = ProcessInfo.processInfo.systemUptime
        await player.send("next")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)
        XCTAssertTrue(player.player.currentItem === next)
        await player.send("pause")
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testReadAheadKeepsVerifiedLocalSuccessors() async throws {
        let (player, _) = try await fixture(cachedNext:true,windowSize:4)
        defer { player.stop() }
        let state = try XCTUnwrap(player.state)
        let manifest = try await player.api.manifest(deviceId:player.deviceId,epoch:state.ownerEpoch,profile:"original")
        let original = player.player.items()
        XCTAssertEqual(original.count,4)
        XCTAssertTrue(original.allSatisfy { ($0.asset as? AVURLAsset)?.url.isFileURL == true })
        for _ in 0..<3 {
            try await player.refreshCachedSuccessors(manifest,expectedRevision:state.queueRevision)
            XCTAssertEqual(player.player.items().map { ObjectIdentifier($0) },original.map { ObjectIdentifier($0) },
                           "Read-ahead must not discard already verified and prebuffered local items")
            XCTAssertTrue(player.player.currentItem === original.first)
            XCTAssertEqual(player.state?.currentTrackId,state.currentTrackId)
        }
    }

    @MainActor func testLostCachedTransitionAcknowledgementRetriesSameIDWithoutReplay() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        await transport.dropNextAcknowledgement()
        let first = try XCTUnwrap(player.player.currentItem)
        let next = player.player.items()[1]
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.player.currentItem === next,"The cached successor must be retained before its acknowledgement")
        await transport.releaseNext()
        for _ in 0..<100 { if await transport.nextCommits == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        // Deferred reconciliation uses bounded backoff rather than retrying on every poll.
        for _ in 0..<500 {
            await player.reconcile()
            if await transport.nextRequests >= 2 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        let requests = await transport.nextRequests
        let commits = await transport.nextCommits
        let ids = await transport.transitionIds
        XCTAssertGreaterThanOrEqual(requests,2,"A lost acknowledgement must actually retry before checking idempotency")
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertTrue(player.player.currentItem === next)
        XCTAssertEqual(player.state?.currentTrackId, 2)
    }

    @MainActor func testThreeCachedSkipsContinueOfflineAndReconcileInOrder() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop() }
        for expected in 2...4 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            let start = ProcessInfo.processInfo.systemUptime
            var completed = false
            let skip = Task { await player.send("next"); completed = true }
            for _ in 0..<500 where !completed { try await Task.sleep(for:.milliseconds(10)) }
            guard completed else {
                await transport.allowTransitionsImmediately(); await transport.releaseNext(); await skip.value
                XCTFail("Cached navigation waited for a blocked server acknowledgement"); return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            let commits = await transport.nextCommits
            XCTAssertEqual(commits,0,"All three local skips must complete before any acknowledgement")
            print("NEXT_LATENCY cached-offline command_ms=\(Int(elapsed*1000)) acknowledgements=\(commits)")
            XCTAssertEqual(player.state?.currentTrackId, expected)
            await player.reconcile()
            XCTAssertEqual(player.state?.currentTrackId, expected)
            await skip.value
        }
        let last = player.player.currentItem
        await transport.allowTransitionsImmediately()
        await transport.releaseNext()
        for _ in 0..<200 {
            await player.reconcile()
            if await transport.nextCommits == 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 3)
        XCTAssertEqual(player.state?.currentTrackId, 4)
        XCTAssertTrue(player.player.currentItem === last, "Intermediate acknowledgements must never reload older songs")
    }

    @MainActor func testUncachedNextDoesNotWaitForStatePreflight() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.holdStateRequests()
        let next = Task { await player.send("next") }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let sent = await transport.nextWaiting
        XCTAssertTrue(sent, "A blocked state GET must not delay an owner skip command")
        await transport.releaseStateRequests()
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseNext()
        await next.value
    }

    @MainActor func testRemoteNextDoesNotWaitForForegroundStateRead() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        try await establishRemoteOwner(player, transport: transport)
        await transport.holdStateRequests()
        let foreground = Task { await player.reconcile(report: false) }
        for _ in 0..<100 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let reading = await transport.stateRequestWaiting
        XCTAssertTrue(reading, "The fixture must hold an actual foreground GET before testing navigation")
        let next = Task { await player.send("next") }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let sent = await transport.nextWaiting
        XCTAssertTrue(sent, "Remote navigation must reach the server before the held foreground GET is released")
        let stillReading = await transport.stateRequestWaiting
        XCTAssertTrue(stillReading)
        // Release every fixture gate even after a failed assertion. Otherwise a
        // late POST could strand the task and obscure the actual regression.
        await transport.allowTransitionsImmediately()
        await transport.releaseStateRequests()
        await transport.releaseNext()
        await foreground.value; await next.value
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(player.state?.ownerDeviceId, "other-device")
        XCTAssertFalse(player.ownsOutput, "A remote skip must not take over audio")
    }

    @MainActor private func establishRemoteOwner(_ player: PlaybackCoordinator, transport: CallResumeTransitionTransport) async throws {
        // AVPlayer progress confirmation schedules an initial reconcile. The
        // public method coalesces overlapping calls; it does not await that poll.
        // Observe completion of the initial progress/heartbeat before changing
        // fixture ownership, then issue a fresh read of that changed owner.
        for _ in 0..<500 where player.reconciling || player.historyRevision == 0 {
            if !player.reconciling { await player.reconcile() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.reconciling, "Initial fixture reconciliation must finish")
        XCTAssertGreaterThan(player.historyRevision, 0, "Initial fixture playback progress must be confirmed")
        await transport.setOwner("other-device")
        // A completed poll may already have queued a coalesced follow-up. Wait
        // for observed ownership, not merely a momentarily idle coordinator.
        for _ in 0..<500 where player.reconciling || player.state?.ownerDeviceId != "other-device" {
            if !player.reconciling { await player.reconcile(report: false) }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.reconciling, "Remote ownership setup must finish before holding foreground reads")
        XCTAssertEqual(player.state?.ownerDeviceId, "other-device")
        XCTAssertFalse(player.ownsOutput)
    }

    @MainActor func testStaleRemoteNextReconcilesWithoutDuplicateAdvance() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        try await establishRemoteOwner(player, transport: transport)
        await transport.advanceExternally()
        await player.send("next")
        for _ in 0..<200 where player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await transport.nextRequests
        let commits = await transport.nextCommits
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(commits, 0, "A rejected command must never be blindly replayed")
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertFalse(player.ownsOutput)
    }

    @MainActor func testRevisionOnlyRejectedNextRefreshesAndRetriesOnceWithSameIdentity() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.allowTransitionsImmediately()
        await transport.rejectNextForPreviewRefill(times: 1)
        await player.send("next")
        let requests = await transport.nextRequests, commits = await transport.nextCommits
        let ids = await transport.transitionIds
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertNil(player.message)
    }

    @MainActor func testRepeatedRevisionConflictsStopAfterOneRetryAndKeepAudio() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        await transport.allowTransitionsImmediately()
        await transport.rejectNextForPreviewRefill(times: 2)
        await player.send("next")
        let requests = await transport.nextRequests, commits = await transport.nextCommits
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(commits, 0)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.message, "Playback changed. Tap the control again to try.")
    }

    @MainActor func testPauseDuringConflictRefreshCancelsRecoveredNext() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        await transport.allowTransitionsImmediately()
        await transport.rejectNextForPreviewRefill(times: 1)
        await transport.holdStateRequests()
        let next = Task { await player.send("next") }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await player.send("pause")
        await transport.releaseStateRequests()
        await next.value
        let requests = await transport.nextRequests, commits = await transport.nextCommits
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testLostNextResponseIsNotAutomaticallyReplayed() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.allowTransitionsImmediately()
        await transport.dropNextAcknowledgement()
        await player.send("next")
        let requests = await transport.nextRequests, commits = await transport.nextCommits
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(commits, 1)
    }

    @MainActor func testInterruptedCachedNextStartsBeforeDelayedAcknowledgement() async throws {
        let (player, transport) = try await fixture(cachedNext:true,audioLifecycle:.legacy)
        defer { player.stop() }
        NotificationCenter.default.post(name:AVAudioSession.interruptionNotification,object:nil,
            userInfo:[AVAudioSessionInterruptionTypeKey:AVAudioSession.InterruptionType.began.rawValue])
        for _ in 0..<100 where player.showsPauseControl { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertFalse(player.showsPauseControl)
        let started = ProcessInfo.processInfo.systemUptime
        var returned = false
        let next = Task { await player.send("next"); returned = true }
        for _ in 0..<200 where !returned { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(returned,"An explicit Next must reactivate and use verified audio without waiting for the server")
        XCTAssertEqual(player.state?.currentTrackId,2)
        if returned {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for:.milliseconds(10)) }
            XCTAssertFalse(player.navigationPending,"Measure real playback progress, not just a local command")
            XCTAssertTrue(player.isPlaying)
            let commits = await transport.nextCommits
            XCTAssertEqual(commits,0,"The acknowledgement must still be held during the measurement")
            print("NEXT_LATENCY interrupted-cached actual_progress_ms=\(Int((ProcessInfo.processInfo.systemUptime-started)*1000)) acknowledgement_held=true")
        }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for:.milliseconds(10)) }
        await transport.allowTransitionsImmediately(); await transport.releaseNext(); await next.value
        for _ in 0..<200 { if await transport.nextCommits == 1 { break }; try await Task.sleep(for:.milliseconds(10)) }
        let commits = await transport.nextCommits
        XCTAssertEqual(commits,1)
        XCTAssertEqual(player.state?.currentTrackId,2,"The late acknowledgement must not replay or skip another song")
    }

    @MainActor func testActivationWaitRetainsOnlyVerifiedCachedNextTransfer() async throws {
        for cached in [true, false] {
            let session = DelayedActivationSession(), probe = StartupCacheProbe()
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 3,
                downloadProbe: probe, audioSession: session, audioLifecycle: .legacy)
            defer { player.stop(); Task { await probe.releaseDownloads() } }
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
            player.cache.invalidate(3)
            await probe.holdDownloads()
            let background = Task { await player.cache.fill(manifest, api: player.api) }
            for _ in 0..<200 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let heldDownload = await probe.waiting
            XCTAssertTrue(heldDownload)
            if !cached { player.cache.invalidate(2) }
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            for _ in 0..<100 where player.showsPauseControl { try await Task.sleep(for: .milliseconds(10)) }
            session.hold = true
            let next = Task { await player.send("next") }
            for _ in 0..<200 where !session.waiting { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(session.waiting, "The session activation must remain held during transfer assertions")
            if cached {
                let cancellations = await probe.cancellations, stillHeld = await probe.waiting
                XCTAssertEqual(cancellations, 0, "Complete authorized local Next need not cancel useful future bytes")
                XCTAssertTrue(stillHeld)
            } else {
                for _ in 0..<200 { if await probe.cancellations > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
                let cancellations = await probe.cancellations
                XCTAssertEqual(cancellations, 1, "Uncached Next must cancel speculative bytes BEFORE activation is released")
            }
            XCTAssertTrue(player.cache.startupPending)
            XCTAssertEqual(player.state?.currentTrackId, 1, "Activation is not permission to advance before it completes")
            session.release()
            for _ in 0..<300 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            await transport.allowTransitionsImmediately(); await transport.releaseNext()
            await next.value
            for _ in 0..<500 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.currentTrackId, 2)
            XCTAssertTrue(player.playbackProgressConfirmed)
            await probe.releaseDownloads(); await background.value
        }
    }

    @MainActor func testPauseAndRapidNextDuringInterruptionActivationCannotAdvance() async throws {
        let session = DelayedActivationSession()
        let (player,transport) = try await fixture(cachedNext:true,audioSession:session,audioLifecycle:.legacy)
        defer { player.stop() }
        NotificationCenter.default.post(name:AVAudioSession.interruptionNotification,object:nil,
            userInfo:[AVAudioSessionInterruptionTypeKey:AVAudioSession.InterruptionType.began.rawValue])
        for _ in 0..<100 where player.showsPauseControl { try await Task.sleep(for:.milliseconds(10)) }
        session.hold = true
        let next = Task { await player.send("next") }
        for _ in 0..<100 where !session.waiting { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(session.waiting)
        await player.send("next") // Coalesce the second tap during activation.
        await player.send("pause")
        session.release(); await next.value
        let requests = await transport.nextRequests
        XCTAssertEqual(requests,0)
        XCTAssertEqual(player.state?.currentTrackId,1)
        XCTAssertEqual(player.player.rate,0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertFalse(player.navigationPending)
    }

    @MainActor func testRecoveryCannotRestartPreviousSongWhileNextAwaitsServer() async throws {
        let (player,transport) = try await fixture()
        defer { player.stop() }
        let original = try XCTUnwrap(player.player.currentItem)
        let next = Task { await player.send("next") }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(player.navigationPending)
        player.player.pause() // The watchdog would see no progress while Next is pending.
        player.recoverServerRoute()
        XCTAssertFalse(player.recovering,"Navigation owns the transition; recovery must not restart the old current song")
        XCTAssertTrue(player.player.currentItem === original)
        XCTAssertEqual(player.state?.currentTrackId,1)
        await transport.allowTransitionsImmediately(); await transport.releaseNext(); await next.value
        for _ in 0..<500 where player.navigationPending { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId,2)
        XCTAssertTrue(player.isPlaying)
    }

    @MainActor func testRapidCachedSkipIsCoalescedUntilPlaybackProgress() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop() }
        await transport.failTransitions(true)
        await player.send("next")
        await player.send("next")
        XCTAssertEqual(player.state?.currentTrackId, 2)
    }

    @MainActor func testRequestedCacheAdmissionFillsOnlyItsTargetAndReplacementTokenFencesLateBytes() async throws {
        let transport = CallResumeTransitionTransport(), probe = StartupCacheProbe()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let bytes = UITestAudiobookAudio.data(seconds: 1)
        await transport.setSize(bytes.count); await transport.setWindowSize(4)
        let manifest = try await api.manifest(deviceId: "fixture", epoch: 1, profile: "original")
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 2 })
        let cache = AudioCache(download: { try await probe.download($0, bytes: bytes) })
        defer { cache.reset() }
        let priority = UUID(); cache.prioritizePlaybackCommand(priority, retainingActiveDownload: false)
        await cache.fill(manifest, api: api, requestedPlayback: (UUID(), 2))
        let ignored = await probe.calls; XCTAssertEqual(ignored, 0)
        await probe.holdDownloads(ignoringCancellation: true)
        let filling = Task { await cache.fill(manifest, api: api, requestedPlayback: (priority, 2)) }
        for _ in 0..<200 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let requested = await probe.requestedIDs; XCTAssertEqual(requested, [2])
        let replacement = UUID(); cache.prioritizePlaybackCommand(replacement, retainingActiveDownload: false)
        await probe.releaseDownloads(); await filling.value
        XCTAssertNil(cache.file(for: media), "Old completion cannot install bytes after its command is superseded")
        cache.finishPlaybackCommand(priority)
        XCTAssertTrue(cache.startupPending, "Old cleanup cannot open the replacement barrier")
        cache.finishPlaybackCommand(replacement)
        XCTAssertFalse(cache.startupPending)
    }

    @MainActor func testFourthSkipUsesRefreshedWindowBeforeLaterAcknowledgementsFinish() async throws {
        try await exerciseRequestedFourthSkip()
    }
    @MainActor func testRequestedSuccessorRetriesIntentionalDeferralAndPreparingWithoutLaterAcknowledgements() async throws {
        for preparing in [false, true] { try await exerciseRequestedFourthSkip(preparingFault: preparing) }
    }
    @MainActor private func exerciseRequestedFourthSkip(preparingFault: Bool? = nil) async throws {
        let downloads = StartupCacheProbe()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 7, downloadProbe: downloads)
        defer { player.stop() }
        for expected in 2...4 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            await player.send("next")
            XCTAssertEqual(player.state?.currentTrackId, expected)
        }
        for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        if let preparingFault { await transport.failRequestedSuccessor(preparing: preparingFault) }
        let probesBefore = await transport.capabilityRequests
        var completed = false
        let start = ProcessInfo.processInfo.systemUptime
        let fourth = Task { await player.send("next"); completed = true }
        await transport.releaseNext() // Commit only 1 -> 2. The next acknowledgement remains held.
        for _ in 0..<500 where !completed || player.navigationPending || !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        let elapsed = ProcessInfo.processInfo.systemUptime-start
        let commitsBeforeRelease = await transport.nextCommits
        XCTAssertTrue(completed, "Replenished, authorized audio must not wait for the other two acknowledgements")
        XCTAssertFalse(player.navigationPending, "Measure real media progress, not just the command returning")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(commitsBeforeRelease, 1)
        let requested = await downloads.requestedIDs
        XCTAssertEqual(requested.filter { $0 > 4 }, [5], "Only the requested successor may bypass speculative admission")
        let probesAfter = await transport.capabilityRequests
        XCTAssertEqual(probesAfter, probesBefore, "Intentional admission/preparation cannot poison the selected route")
        if preparingFault != nil { let faults = await transport.requestedManifestFaults; XCTAssertEqual(faults, 1) }
        XCTAssertEqual(player.state?.currentTrackId, 5)
        print("NEXT_LATENCY refreshed-window actual_progress_ms=\(Int(elapsed*1000)) previous_acknowledgements_remaining=2")
        await transport.allowTransitionsImmediately(); await transport.releaseNext()
        await fourth.value
        for _ in 0..<500 { if await transport.nextCommits == 4 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 4)
        XCTAssertEqual(player.state?.currentTrackId, 5, "Acknowledgements must preserve the audible queue order")
    }

    @MainActor func testAcknowledgementsDrainingStartsUncachedNextWithoutWaitingForTargetDownloadCancellation() async throws {
        let downloads = StartupCacheProbe()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 7, downloadProbe: downloads)
        defer { player.stop(); Task { await downloads.releaseDownloads(); await transport.allowTransitionsImmediately(); await transport.releaseNext() } }
        for _ in 2...4 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            await player.send("next")
        }
        for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        await downloads.holdDownloads(ignoringCancellation: true)
        var completed = false
        let fourth = Task { await player.send("next"); completed = true }
        await transport.releaseNext()
        for _ in 0..<200 { if await downloads.waiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await downloads.waiting; XCTAssertTrue(waiting)
        await transport.allowTransitionsImmediately(); await transport.releaseNext()
        for _ in 0..<500 where !completed || !player.playbackProgressConfirmed || player.state?.currentTrackId != 5 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(completed, "The command must not join a cancellation-insensitive target transfer")
        XCTAssertEqual(player.state?.currentTrackId, 5); XCTAssertTrue(player.playbackProgressConfirmed)
        let stillHeld = await downloads.waiting; XCTAssertTrue(stillHeld)
        let requests = await transport.nextRequests; XCTAssertEqual(requests, 4, "Three cached transitions and one normal Next are sent exactly once")
        await downloads.releaseDownloads(); await fourth.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.state?.currentTrackId, 5)
        let after = await transport.nextRequests; XCTAssertEqual(after, requests)
    }

    @MainActor func testPauseCancelsRequestedSuccessorPreparationRetryWithoutExtraDownloads() async throws {
        let downloads = StartupCacheProbe()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 7, downloadProbe: downloads)
        defer { player.stop(); Task { await transport.allowTransitionsImmediately(); await transport.releaseNext() } }
        for _ in 2...4 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            await player.send("next")
        }
        for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        await transport.failRequestedSuccessor(preparing: true, attempts: 100)
        var completed = false
        let fourth = Task { await player.send("next"); completed = true }
        await transport.releaseNext()
        for _ in 0..<200 { if await transport.requestedManifestFaults > 0 { break }; try await Task.sleep(for: .milliseconds(5)) }
        let beforePause = await transport.requestedManifestFaults; XCTAssertEqual(beforePause, 1)
        let pause = Task { await player.send("pause") }
        for _ in 0..<100 where !completed { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(completed, "Pause must cancel the target's retry wait promptly")
        XCTAssertEqual(player.player.rate, 0)
        let requested = await downloads.requestedIDs; XCTAssertTrue(requested.filter { $0 > 4 }.isEmpty)
        let afterPause = await transport.requestedManifestFaults; XCTAssertEqual(afterPause, beforePause)
        await transport.allowTransitionsImmediately(); await transport.releaseNext()
        await fourth.value; await pause.value
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testPauseCancelsSkipWaitingForCachedAcknowledgements() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 7)
        defer { player.stop() }
        for _ in 0..<3 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            await player.send("next")
        }
        for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        var skipped = false
        let skip = Task { await player.send("next"); skipped = true }
        await Task.yield()
        let pause = Task { await player.send("pause") }
        for _ in 0..<200 where !skipped { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(skipped, "Pause must cancel a waiting manual skip without waiting for network acknowledgements")
        XCTAssertEqual(player.player.rate, 0)
        await transport.allowTransitionsImmediately(); await transport.releaseNext()
        await skip.value; await pause.value
        XCTAssertEqual(player.state?.currentTrackId, 4)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }
    @MainActor func testChangedAcknowledgedTailStopsBeforeSendingStaleTransitions() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop() }
        for expected in 2...4 {
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for:.milliseconds(10)) }
            await player.send("next")
            XCTAssertEqual(player.state?.currentTrackId,expected)
        }
        await transport.removeUpcomingOnAcknowledgement()
        await transport.releaseNext()
        for _ in 0..<200 where player.message != "The queue changed. Tap Play to continue." { try await Task.sleep(for:.milliseconds(10)) }
        let requests = await transport.nextRequests
        XCTAssertEqual(requests,1,"A changed queue must reject the remaining local journal before another command")
        XCTAssertEqual(player.message,"The queue changed. Tap Play to continue.")
        XCTAssertEqual(player.player.rate,0)
        XCTAssertFalse(player.showsPauseControl)
        // A later successful poll may prepare the server's current song, but
        // must retain both the pause and its explanation until explicit Play.
        await player.reconcile(report: false)
        for _ in 0..<200 where player.state?.currentTrackId != 2 || player.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertEqual(player.message,"The queue changed. Tap Play to continue.")
        XCTAssertEqual(player.player.rate,0)
        XCTAssertFalse(player.showsPauseControl)
        await transport.releaseNext()
    }

    @MainActor func testOwnershipTransferRevokesInFlightCacheWorkAndKeepsCompletedFiles() async throws {
        for ignoresCancellation in [false, true] {
            let probe = StartupCacheProbe()
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 3, downloadProbe: probe)
            defer { player.stop(); Task { await probe.releaseDownloads() } }
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
            let complete = try XCTUnwrap(manifest.items.first { $0.trackId == 1 })
            let future = try XCTUnwrap(manifest.items.first { $0.trackId == 3 })
            let original = try XCTUnwrap(player.cache.file(for: complete))
            player.cache.invalidate(3)
            await probe.holdDownloads(ignoringCancellation: ignoresCancellation)
            let background = Task { await player.cache.fill(manifest, api: player.api) }
            for _ in 0..<200 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let waiting = await probe.waiting
            XCTAssertTrue(waiting)
            XCTAssertGreaterThan(player.cache.reservedBytes, 0)
            await transport.setOwner("other-device")
            await player.reconcile(report: false)
            XCTAssertFalse(player.ownsOutput)
            if ignoresCancellation {
                XCTAssertGreaterThan(player.cache.reservedBytes, 0, "The cancelled transfer retains its reservation until its late result drains")
            } else {
                for _ in 0..<200 { if await probe.cancellations > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
                let cancelled = await probe.cancellations
                XCTAssertEqual(cancelled, 1, "Cancelling only the parent read-ahead task cannot revoke the cache worker")
            }
            await probe.releaseDownloads()
            await background.value
            XCTAssertEqual(player.cache.reservedBytes, 0)
            XCTAssertEqual(player.cache.file(for: complete), original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
            XCTAssertNil(player.cache.file(for: future), "A late old-owner download cannot publish after the handoff")
        }
    }

    @MainActor func testUncachedStartupPreemptsReadAheadUntilAudioAdvances() async throws {
        let probe = StartupCacheProbe()
        let audio = try UITestAudiobookAudio.make()
        defer { try? FileManager.default.removeItem(at: audio) }
        var installedUncached = false
        var pausedAtInstall = false
        var cache: AudioCache?
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, downloadProbe: probe, makePlayerItem: { url in
            if !url.isFileURL { installedUncached = true; pausedAtInstall = cache?.startupPending == true }
            return AVPlayerItem(url: audio)
        })
        cache = player.cache
        defer { player.stop() }
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        await probe.holdDownloads()
        player.cache.invalidate(3)
        let background = Task { await player.cache.fill(manifest, api: player.api) }
        for _ in 0..<200 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await probe.waiting
        XCTAssertTrue(waiting)
        player.cache.invalidate(2)
        for item in player.player.items().dropFirst() { player.player.remove(item) }
        await transport.allowTransitionsImmediately()
        let start = ProcessInfo.processInfo.systemUptime
        await player.send("next")
        for _ in 0..<500 where !installedUncached || !player.isPlaying || player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(installedUncached)
        XCTAssertTrue(pausedAtInstall, "A full-file cache download must not compete with the uncached item startup")
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.navigationPending)
        let cancellations = await probe.cancellations
        XCTAssertGreaterThan(cancellations, 0)
        print("NEXT_LATENCY uncached actual_progress_ms=\(Int((ProcessInfo.processInfo.systemUptime-start)*1000)) background_cancelled=\(cancellations)")
        await probe.releaseDownloads()
        await background.value
    }

    @MainActor func testRejectedCachedTransitionStopsAndDoesNotReplayOldTrack() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        await transport.rejectTransitions()
        await player.send("next")
        for _ in 0..<100 where player.showsPauseControl { try await Task.sleep(for: .milliseconds(10)) }
        await player.reconcile()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testCancelledReadAheadKeepsUsefulDownloadAndReportsItReady() async throws {
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let data = Data("""
        {"owner_epoch":1,"queue_revision":1,"retry_after_seconds":1,"items":[{"track_id":1,"profile":"original","state":"ready","size_bytes":4,"mime_type":"audio/mpeg","url":"/api/v1/stream/1"}]}
        """.utf8)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(Manifest.self, from: data)
        let probe = CacheDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) })
        defer { cache.reset() }
        let first = Task { await cache.fill(manifest, api: api) }
        for _ in 0..<100 { if await probe.calls == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        first.cancel()
        await cache.fill(manifest, api: api)
        await first.value
        let calls = await probe.calls
        XCTAssertEqual(calls, 1, "A queue refresh must adopt, not restart, a useful download")
        XCTAssertNotNil(cache.file(for: manifest.items[0]))
        XCTAssertEqual(cache.items.first?.state, "ready")
    }

    @MainActor func testServerPriorityDeferralKeepsRouteHealthyAndRetriesAfterShortAdmissionDelay() async throws {
        let transport = PriorityDeferralAPITransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(Manifest.self, from: Data("""
        {"owner_epoch":1,"queue_revision":1,"retry_after_seconds":1,"items":[{"track_id":1,"profile":"original","state":"ready","size_bytes":4,"mime_type":"audio/mpeg","url":"/api/v1/stream/1"},{"track_id":2,"profile":"original","state":"ready","size_bytes":4,"mime_type":"audio/mpeg","url":"/api/v1/stream/2"}]}
        """.utf8))
        var now = 0.0, requests = 0
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let driver = CacheResumableDownloads(perform: { _, request, _, _, _ in
            requests += 1
            try! Data([1, 2, 3, 4]).write(to: file)
            let response = HTTPURLResponse(url: request.url!, statusCode: requests == 1 ? 503 : 200,
                httpVersion: "HTTP/1.1", headerFields: requests == 1
                    ? ["X-Arrify-Deferred": "playback-priority", "Retry-After": "999"] : [:])!
            return .init(file: file, response: response, error: nil, resumeData: nil,
                totalWritten: 4, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
        })
        let cache = AudioCache(uptime: { now }, resumableDownloads: driver)
        defer { cache.reset(); driver.shutdown(); try? FileManager.default.removeItem(at: file) }
        let probesBefore = await transport.probes
        await cache.fill(manifest, api: api)
        XCTAssertEqual(requests, 1, "A deliberate admission response defers the entire speculative pass, not just one asset")
        XCTAssertNil(cache.file(for: manifest.items[0]))
        XCTAssertEqual(cache.reservedBytes, 0)
        let connection = await api.connection()
        XCTAssertTrue(connection.connected)
        XCTAssertFalse(connection.degraded, "An intentional priority503 is not a backend/transport failure")
        let probesAfter = await transport.probes
        XCTAssertEqual(probesAfter, probesBefore, "No alternate-route probe may be emitted for intentional admission")
        now = 4.9
        await cache.fill(manifest, api: api)
        XCTAssertEqual(requests, 1, "Honor the bounded5-second admission hint without immediately spinning")
        now = 5.1
        await cache.fill(manifest, api: api)
        XCTAssertEqual(requests, 3, "Resume both eligible assets promptly without a30-second transfer-failure penalty")
        XCTAssertNotNil(cache.file(for: manifest.items[0]))
        XCTAssertNotNil(cache.file(for: manifest.items[1]))
        XCTAssertEqual(cache.reservedBytes, 0)
    }

    @MainActor func testNewSelectionPreemptsPrefetchBeforeStateAndKeepsPriorityUntilTargetProgress() async throws {
        let probe = StartupCacheProbe()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3, downloadProbe: probe)
        defer { player.stop(); Task { await transport.releaseStateRequests(); await transport.releaseCommittedSelection(); await probe.releaseDownloads() } }
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        player.cache.invalidate(3)
        await probe.holdDownloads()
        let background = Task { await player.cache.fill(manifest, api: player.api) }
        for _ in 0..<200 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let downloading = await probe.waiting
        XCTAssertTrue(downloading, "Hold an actual speculative transfer before accepting the new Play")
        player.cache.invalidate(2)
        XCTAssertNil(player.cache.completedMedia(2), "The new request must be uncached while transfer 3 remains held")
        let original = try XCTUnwrap(player.player.currentItem)
        await transport.holdStateRequests()
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "fixture"), trackId: 2) }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let reading = await transport.stateRequestWaiting
        XCTAssertTrue(reading)
        for _ in 0..<200 { if await probe.cancellations > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = await probe.cancellations
        XCTAssertEqual(cancelled, 1, "Predictive transfer must yield before state, activation or command ACK")
        XCTAssertTrue(player.cache.startupPending)
        XCTAssertTrue(player.player.currentItem === original, "A priority request must not replace old audio before authorization")
        let oldTime = player.player.currentTime().seconds
        try await Task.sleep(for: .milliseconds(300))
        player.checkPlaybackProgress()
        XCTAssertGreaterThan(player.player.currentTime().seconds, oldTime + 0.05)
        XCTAssertTrue(player.cache.startupPending, "Old-song progress must not release the new selection's priority")
        let calls = await probe.calls
        await player.cache.fill(manifest, api: player.api)
        let callsWhileHeld = await probe.calls
        XCTAssertEqual(callsWhileHeld, calls, "No new predictive request may enter while the command is blocked")
        await transport.holdCommittedSelection()
        await transport.releaseStateRequests()
        for _ in 0..<200 { if await transport.selectionResponseWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let committed = await transport.selectionResponseWaiting
        XCTAssertTrue(committed)
        XCTAssertTrue(player.cache.startupPending, "Priority must cover the command's actual network wait")
        await transport.releaseCommittedSelection()
        await selection.value
        for _ in 0..<500 where player.cache.startupPending || !player.playbackProgressConfirmed || player.state?.currentTrackId != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertFalse(player.cache.startupPending, "Only matching target progress releases the startup barrier")
        await probe.releaseDownloads()
        await background.value
    }

    @MainActor func testSupersededSelectionCannotReleaseReplacementPriority() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releasePoll(); await transport.releaseStateRequests(); await transport.releaseCommittedSelection() } }
        requireUncachedSelectionTargets([2, 3], player: player)
        await transport.holdStateRequests()
        let first = Task { await player.play(source: LibrarySource(kind: "albums", id: "old"), trackId: 2) }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.holdCommittedSelection()
        let replacement = Task { await player.play(source: LibrarySource(kind: "albums", id: "new"), trackId: 3) }
        for _ in 0..<200 where player.selectingTrackID != 3 { try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseStateRequests()
        await first.value
        for _ in 0..<200 { if await transport.selectionResponseWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.selectionResponseWaiting
        XCTAssertTrue(held)
        XCTAssertTrue(player.cache.startupPending, "The stale first command's defer cannot clear its replacement's barrier")
        let selected = await transport.selectedTracks
        XCTAssertEqual(selected, [3], "Superseded Play cannot send a mutation")
        await transport.releaseCommittedSelection()
        await replacement.value
        for _ in 0..<500 where player.cache.startupPending || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 3)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertFalse(player.cache.startupPending)
    }

    @MainActor func testPauseReleasesSelectionPriorityWhileItsStateReadIsStillHeld() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releasePoll(); await transport.releaseStateRequests(); await transport.releaseCommittedSelection() } }
        requireUncachedSelectionTargets([2], player: player)
        await transport.holdStateRequests()
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "fixture"), trackId: 2) }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.cache.startupPending)
        let pause = Task { await player.send("pause") }
        for _ in 0..<200 where player.cache.startupPending { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.cache.startupPending, "Pause must release the priority synchronously, without waiting for held transport")
        XCTAssertEqual(player.player.rate, 0)
        await transport.releaseStateRequests()
        await selection.value; await pause.value
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.cache.startupPending)
        let selected = await transport.selectedTracks
        XCTAssertTrue(selected.isEmpty)
    }

    @MainActor func testCancelledSelectionReleasesPriorityBeforeCancellationInsensitiveStateDrains() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releasePoll(); await transport.releaseStateRequests(); await transport.releaseCommittedSelection() } }
        requireUncachedSelectionTargets([2], player: player)
        await transport.holdStateRequests()
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "fixture"), trackId: 2) }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.cache.startupPending)
        selection.cancel()
        for _ in 0..<200 where player.cache.startupPending { try await Task.sleep(for: .milliseconds(10)) }
        let stillReading = await transport.stateRequestWaiting
        XCTAssertTrue(stillReading, "The held transport intentionally ignores cancellation")
        XCTAssertFalse(player.cache.startupPending, "Cancellation releases command priority before the old operation drains")
        await transport.releaseStateRequests()
        await selection.value
        let selected = await transport.selectedTracks
        XCTAssertTrue(selected.isEmpty)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testRejectedUncachedNextReleasesPriorityForExistingQueue() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.rejectTransitions()
        await player.send("next")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertFalse(player.cache.startupPending, "A rejected command has no authorized media startup to retain priority")
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        await player.cache.fill(manifest, api: player.api)
        let next = try XCTUnwrap(manifest.items.first { $0.trackId == 2 })
        XCTAssertNotNil(player.cache.file(for: next), "Predictive work must be admitted again for the current valid queue")
    }

    @MainActor func testSelectionFeedbackAppearsBeforeSlowStateRequestAndClearsOnStop() async throws {
        let (player, transport) = try await fixture()
        await transport.holdStateRequests()
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "fixture"), trackId: 2) }
        for _ in 0..<500 {
            if player.selectingTrackID == 2, await transport.stateRequestWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await transport.stateRequestWaiting
        XCTAssertTrue(waiting, "The selection must remain blocked on state, not finish before the assertion")
        XCTAssertEqual(player.rowStatus(for: 2), .preparing)
        XCTAssertEqual(player.state?.currentTrackId, 1, "Feedback must not pretend the server has changed songs")
        player.stop()
        XCTAssertNil(player.selectingTrackID)
        await transport.releaseStateRequests()
        await selection.value
        XCTAssertNil(player.selectingTrackID)
        XCTAssertNil(player.state)
    }

    @MainActor func testBackgroundProtectionPrecedesRemovalAndExpiresSynchronously() async throws {
        let assertions = RecordingBackgroundTasks()
        let (player, transport) = try await fixture(backgroundTasks: assertions)
        defer { player.stop() }
        var protectedOldItem = false
        assertions.onPreparation = { [weak player] in protectedOldItem = player?.player.currentItem != nil }
        let next = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.delayMedia()
        await transport.releaseNext()
        await next.value
        for _ in 0..<500 { if await transport.mediaWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(protectedOldItem)
        let identifier = try XCTUnwrap(assertions.preparation)
        XCTAssertFalse(assertions.ended.contains(identifier))
        assertions.expirations[identifier]?()
        XCTAssertTrue(assertions.ended.contains(identifier), "Expiration must end the assertion before returning")
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.navigationPending)
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(player.playbackFailed)
        XCTAssertEqual(assertions.ended.filter { $0 == identifier }.count, 1)
    }

    @MainActor func testPreparationProtectionCoversDelayedActivation() async throws {
        let assertions = RecordingBackgroundTasks()
        let session = DelayedActivationSession()
        let (player, transport) = try await fixture(audioSession: session, backgroundTasks: assertions)
        defer { session.release(); player.stop() }
        let next = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        session.hold = true
        await transport.setPosition(60)
        await transport.releaseNext()
        await next.value
        for _ in 0..<500 where !session.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.waiting)
        let identifier = try XCTUnwrap(assertions.preparation)
        XCTAssertFalse(assertions.ended.contains(identifier))
        // Rewinding during activation must reset the progress baseline instead
        // of holding protection until the old position is reached again.
        let rewound = await player.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(rewound)
        XCTAssertFalse(assertions.ended.contains(identifier))
        session.release()
        for _ in 0..<500 where !assertions.ended.contains(identifier) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(assertions.ended.contains(identifier))
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(assertions.ended.filter { $0 == identifier }.count, 1)
    }

    @MainActor func testBufferedTransitionKeepsProtectionAndPauseWinsOverActivation() async throws {
        let assertions = RecordingBackgroundTasks()
        let session = DelayedActivationSession()
        let (player, transport) = try await fixture(audioSession: session, backgroundTasks: assertions)
        defer { session.release(); player.stop() }
        let first = try XCTUnwrap(player.player.currentItem)
        let next = player.player.items()[1]
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        session.hold = true
        await transport.releaseNext()
        for _ in 0..<500 where !session.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.waiting)
        XCTAssertTrue(player.player.currentItem === next)
        let identifier = try XCTUnwrap(assertions.preparation)
        XCTAssertFalse(assertions.ended.contains(identifier))
        await player.send("pause")
        session.release()
        for _ in 0..<100 where !assertions.ended.contains(identifier) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(assertions.ended.contains(identifier))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testExpiredOldPreparationCannotCancelNewTrack() async throws {
        let assertions = RecordingBackgroundTasks()
        let (player, transport) = try await fixture(backgroundTasks: assertions)
        defer { player.stop() }
        let old = try XCTUnwrap(assertions.preparation)
        let next = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.delayMedia()
        await transport.releaseNext()
        await next.value
        for _ in 0..<500 { if await transport.mediaWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let current = try XCTUnwrap(assertions.preparation)
        XCTAssertNotEqual(old, current)
        assertions.expirations[old]?()
        XCTAssertFalse(player.playbackFailed)
        XCTAssertFalse(assertions.ended.contains(current))
        await transport.releaseMedia()
        for _ in 0..<500 where !assertions.ended.contains(current) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertEqual(assertions.ended.filter { $0 == current }.count, 1)
    }

    @MainActor func testRestartWaitsForPreviousAudioDeactivation() async throws {
        let session = DelayedDeactivationSession()
        let (player, _) = try await fixture(audioSession: session)
        defer { session.release(); player.stop() }
        session.hold = true
        player.stop()
        for _ in 0..<100 where !session.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.waiting)
        player.stop() // Repeated teardown must join the same ordered handoff.
        let activations = session.activations
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        await player.cache.fill(manifest, api: player.api)
        let resume = Task { await player.send("resume") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.activations, activations, "New activation must wait for outstanding deactivation")
        session.release()
        await resume.value
        for _ in 0..<500 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(session.activations, activations)
    }

    @MainActor func testFailedManualNextReleasesNavigationGate() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.failTransitions(true)
        await player.send("next")
        XCTAssertFalse(player.navigationPending)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testPauseWinsOverDelayedRetryActivation() async throws {
        let session = DelayedActivationSession()
        let (player, _) = try await fixture(audioSession: session)
        defer { player.stop() }
        session.hold = true
        player.retry()
        for _ in 0..<100 where !session.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.waiting)
        await player.send("pause")
        session.release()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testForegroundKeepsCurrentItemAndVerifiedRoute() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        for _ in 0..<500 where player.reconciling { try await Task.sleep(for: .milliseconds(10)) }
        let probes = await transport.capabilityRequests
        let item = player.player.currentItem
        await player.foregrounded()
        let after = await transport.capabilityRequests
        XCTAssertEqual(after, probes)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testRepeatedNextDoesNotQueueDuringRequestOrPreparation() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        let next = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.navigationPending)
        for _ in 0..<6 { await player.send("next") }
        await transport.delayMedia()
        await transport.releaseNext()
        await next.value
        for _ in 0..<500 { if await transport.mediaWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.navigationPending)
        for _ in 0..<6 { await player.send("next") }
        let count = await transport.nextRequests
        XCTAssertEqual(count, 1)
        await transport.releaseMedia()
        for _ in 0..<500 where player.navigationPending {
            player.checkPlaybackProgress()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(player.navigationPending)
        XCTAssertEqual(player.state?.currentTrackId, 2)
    }

    @MainActor func testChangedTrackWhileNextWaitsForStateDoesNotSkipAgain() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        for _ in 0..<500 where player.reconciling { try await Task.sleep(for: .milliseconds(10)) }
        await transport.advanceExternally()
        await player.send("next")
        // Owner navigation sends immediately; the server rejects stale song/revision
        // fences, then reconciliation adopts the external advance without skipping.
        for _ in 0..<200 where player.state?.currentTrackId != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await transport.nextRequests
        let commits = await transport.nextCommits
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertFalse(player.navigationPending)
    }

    @MainActor func testSlowMetadataDoesNotBlockAudioTransition() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.delayMetadata()
        let next = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseNext()
        await next.value
        for _ in 0..<500 where player.navigationPending {
            player.checkPlaybackProgress()
            try await Task.sleep(for: .milliseconds(20))
        }
        let held = await transport.metadataWaiting
        XCTAssertTrue(held)
        XCTAssertFalse(player.navigationPending)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        await transport.releaseMetadata()
    }

    @MainActor func testAirPlayGroupChangePreservesItemAndLastReceiverLossPauses() async throws {
        let session = GroupRouteSession()
        let (player, _) = try await fixture(audioSession: session)
        defer { player.stop() }
        let item = player.player.currentItem
        let activations = session.activations
        player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(player.showsPauseControl)
        XCTAssertEqual(session.activations, activations)
        player.player.pause()
        player.recoverServerRoute()
        XCTAssertFalse(player.recovering, "Do not rebuild the item during AirPlay negotiation")
        session.usesAirPlay = false
        player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testNextItemWaitsForServerConfirmationAndDelayedPollCannotRestoreOldSong() async throws {
        let (player, transport) = try await fixture(restrictDownloadsAfterWarmup: true)
        defer { player.stop() }
        XCTAssertEqual(player.player.actionAtItemEnd, .pause)
        let first = try XCTUnwrap(player.player.currentItem)
        // Wait for the real-start heartbeat to finish so the deliberately held
        // GET belongs to this task, not a coalesced background reconciliation.
        for _ in 0..<500 where player.reconciling || player.historyRevision == 0 {
            if !player.reconciling { await player.reconcile() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.reconciling)
        XCTAssertGreaterThan(player.historyRevision, 0)
        let next = player.player.items()[1]
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        let successor = try XCTUnwrap(manifest.items.first { $0.trackId == 2 })
        XCTAssertNil(player.cache.file(for: successor), "This regression requires an uncached successor")
        XCTAssertNotEqual(next.status, .failed)
        await transport.delayPoll()
        let poll = Task { await player.reconcile() }
        for _ in 0..<500 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let delayedPollStarted = await transport.pollWaiting
        XCTAssertTrue(delayedPollStarted, "Establish the delayed response before simulating the track ending")
        guard delayedPollStarted else {
            poll.cancel(); await transport.releasePoll(); await poll.value
            return
        }
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.nextWaiting
        XCTAssertTrue(waiting)
        XCTAssertNil(player.cache.file(for: successor))
        XCTAssertTrue(player.player.items().contains { $0 === next })
        XCTAssertTrue(player.player.currentItem === first, "Never play the next item before its command is acknowledged")
        await transport.releaseNext()
        for _ in 0..<100 where player.player.currentItem !== next { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === next)
        await transport.releasePoll()
        await poll.value
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === next)
        let observations = await transport.observations
        XCTAssertFalse(observations.contains { $0.current == 1 && $0.afterNext })
    }

    @MainActor func testFailedTransitionCannotReplayEndedSongAtOldCursor() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.failTransitions(true)
        let first = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<500 where player.message != "Could not confirm the next song. Tap Next to retry." {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.message, "Could not confirm the next song. Tap Next to retry.")
        await player.reconcile()
        XCTAssertTrue(player.player.currentItem === first)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        await transport.failTransitions(false)
        let resume = Task { await player.send("resume") }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseNext()
        await resume.value
        XCTAssertEqual(player.state?.currentTrackId, 2)
    }

    @MainActor func testEndedTrackContinuesAfterConnectionReturnsWithoutManualNext() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        await transport.failTransitions(true)
        let first = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        try await postNaturalMusicEnd(player, item: first)
        for _ in 0..<500 where player.message != "Could not confirm the next song. Tap Next to retry." {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertTrue(player.player.currentItem === first)
        await transport.allowTransitionsImmediately()
        await transport.failTransitions(false)
        player.resumeEndedAfterConnection(now: ProcessInfo.processInfo.systemUptime + 20)
        for _ in 0..<200 where player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertFalse(player.player.currentItem === first)
    }

    @MainActor func testInterruptionReportSurvivesOverlappingPoll() async throws {
        let (player, transport) = try await fixture(audioLifecycle: .legacy)
        defer { player.stop() }
        // Wait for any fixture observation to finish before holding this poll.
        for _ in 0..<500 where player.reconciling { try await Task.sleep(for: .milliseconds(20)) }
        await transport.delayPoll()
        let poll = Task { await player.reconcile(report: false) }
        for _ in 0..<500 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(20)) }
        let waiting = await transport.pollWaiting
        XCTAssertTrue(waiting)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        // Let the interruption's task encounter the held poll.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        await transport.releasePoll()
        await poll.value
        for _ in 0..<500 { if await transport.observations.contains(where: { $0.observed == "interrupted" }) { break }; try await Task.sleep(for: .milliseconds(20)) }
        let observations = await transport.observations
        XCTAssertTrue(observations.contains { $0.observed == "interrupted" })
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testCallInterruptionPreservesItemAndDoesNotOverrideUserPause() async throws {
        let (player, transport) = try await fixture(audioLifecycle: .legacy)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        for _ in 0..<100 { if await transport.observations.contains(where: { $0.observed == "interrupted" }) { break }; try await Task.sleep(for: .milliseconds(20)) }
        let interrupted = await transport.observations
        XCTAssertTrue(interrupted.contains { $0.observed == "interrupted" })
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertTrue(player.player.currentItem === item)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        for _ in 0..<100 where !player.showsPauseControl { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(player.showsPauseControl)
        XCTAssertTrue(player.player.currentItem === item)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        await player.send("pause")
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        XCTAssertFalse(player.showsPauseControl)
    }
    @MainActor func testPlaybackURLResolutionPrefersCacheBeforeAndAfterRemoteSuccess() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        for origin in ["https://public.fixture.invalid", "https://192.168.1.60:9443"] {
            let remoteURL = URL(string: origin + "/api/v1/stream/1")!
            var called = false
            let immediate = try await player.resolvePlaybackURL(local: { file }, valid: { true }, remote: {
                called = true; return remoteURL
            })
            XCTAssertEqual(immediate, file)
            XCTAssertFalse(called, "Usable cached audio must not start a route lookup or grant request for \(origin)")
            var completed: URL?
            let raced = try await player.resolvePlaybackURL(local: { completed }, valid: { true }, remote: {
                completed = file; return remoteURL
            })
            XCTAssertEqual(raced, file, "The last cache lookup must happen after the remote await for either public or private routes")
        }
    }

    @MainActor func testPlaybackURLResolutionUsesNewCacheOnlyForTransientTransportFailures() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        for code in [URLError.Code.timedOut, .networkConnectionLost, .notConnectedToInternet] {
            var completed: URL?
            let result = try await player.resolvePlaybackURL(local: { completed }, valid: { true }, remote: {
                completed = file; throw URLError(code)
            })
            XCTAssertEqual(result, file, "A completed local file may rescue a transient transport failure: \(code)")
        }
        let terminal: [Error] = [
            APIError.rejected(status: 403, code: "account_disabled", message: "Account unavailable."),
            APIError.rejected(status: 409, code: "playback_changed", message: "Playback changed."),
            APIError.serverChanged, APIError.signInRequired, APIError.invalidResponse,
            URLError(.serverCertificateUntrusted), URLError(.cancelled), CancellationError()
        ]
        for error in terminal {
            var completed: URL?
            do {
                _ = try await player.resolvePlaybackURL(local: { completed }, valid: { true }, remote: {
                    completed = file; throw error
                })
                XCTFail("A local file cannot erase an account, identity, conflict, trust, protocol or cancellation barrier: \(type(of: error))")
            } catch { /* Expected: the remote failure keeps its original semantics. */ }
        }
    }

    @MainActor func testPlaybackURLResolutionRejectsCacheAfterSelectionWasSuperseded() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        for transportFails in [false, true] {
            var valid = true, completed: URL?
            do {
                _ = try await player.resolvePlaybackURL(local: { completed }, valid: { valid }, remote: {
                    completed = file; valid = false
                    if transportFails { throw URLError(.networkConnectionLost) }
                    return URL(string: "https://fixture.invalid/api/v1/stream/1")!
                })
                XCTFail("A newer Pause, selection or owner must win even if cache becomes ready during the retired request")
            } catch { /* Expected cancellation/retired-operation failure. */ }
        }
    }

    @MainActor func testHealthyCachedRecoveryReopensLocallyWhenEveryServerRequestFails() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        let first = try XCTUnwrap(player.player.currentItem), playID = player.state?.playId
        await transport.setNetworkUnavailable(true)
        player.recoverServerRoute()
        for _ in 0..<600 where player.recovering || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.recovering)
        XCTAssertTrue(player.playbackProgressConfirmed, "A no-progress recovery must reopen complete local audio without needing a server grant")
        XCTAssertFalse(player.playbackFailed)
        XCTAssertFalse(player.player.currentItem === first)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertEqual(player.cache.file(for: media), file)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertEqual(player.state?.playId, playID)
    }

    @MainActor func testRecoveryRechecksCacheCompletedWhileManifestWasHeld() async throws {
        var requestedURLs: [URL] = []
        let (player, transport) = try await fixture(cachedNext: true, makePlayerItem: { url in
            requestedURLs.append(url); return AVPlayerItem(url: url)
        })
        defer { player.stop(); Task { await transport.releaseCurrentManifest() } }
        for _ in 0..<300 where !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(saved.items.first { $0.trackId == 1 })
        player.cache.invalidate(1)
        await transport.holdCurrentManifest()
        player.recoverServerRoute()
        for _ in 0..<300 { if await transport.currentManifestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.currentManifestWaiting
        XCTAssertTrue(held, "Exercise an actual recovery manifest await before completing the cached file")
        await player.cache.fill(saved, api: player.api)
        let completed = try XCTUnwrap(player.cache.file(for: media))
        let before = requestedURLs.count
        await transport.releaseCurrentManifest()
        for _ in 0..<300 where requestedURLs.count == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(requestedURLs.count, before)
        if requestedURLs.count > before {
            XCTAssertEqual(requestedURLs[before], completed, "The FIRST replacement must use the newly ready file; a later retry must not hide an initial server-stream miss")
        }
        for _ in 0..<600 where player.recovering || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, completed)
    }

    @MainActor func testRecoveryActivationFailurePreservesCacheForTheNextLocalAttempt() async throws {
        let audio = DelayedActivationSession()
        let (player, transport) = try await fixture(cachedNext: true, audioSession: audio)
        defer { audio.release(); player.stop() }
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        audio.hold = true; audio.failure = URLError(.timedOut)
        await transport.setNetworkUnavailable(true)
        player.recoverServerRoute()
        for _ in 0..<400 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(audio.waiting, "Hold recovery activation after the local replacement becomes ready")
        XCTAssertEqual(player.player.currentItem?.status, .readyToPlay)
        audio.failure = nil; audio.release()
        // The held call captured its failure; only the next activation succeeds.
        for _ in 0..<600 where player.recovering || !player.playbackProgressConfirmed {
            XCTAssertEqual(player.cache.file(for: media), file, "An audio-session failure must not quarantine playable local bytes")
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.recovering)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertEqual(player.cache.file(for: media), file)
    }

    @MainActor func testExplicitCachedNextEscapesHeldCurrentRecoveryWhileOffline() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releaseCurrentManifest() } }
        let next = try XCTUnwrap(player.cache.completedMedia(2)), file = try XCTUnwrap(player.cache.file(for: next))
        player.cache.invalidate(1)
        await transport.holdCurrentManifest()
        player.recoverServerRoute()
        for _ in 0..<300 { if await transport.currentManifestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.currentManifestWaiting
        XCTAssertTrue(held)
        XCTAssertTrue(player.recovering)
        await transport.setNetworkUnavailable(true)
        let skip = Task { await player.send("next") }
        for _ in 0..<500 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 2, "A stalled current item must not force a ready explicit Next through the unavailable server")
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        await transport.releaseCurrentManifest(); await skip.value
        XCTAssertEqual(player.state?.currentTrackId, 2, "The retired recovery response cannot restore the previous song")
    }

    @MainActor func testExplicitCachedNextRebuildsEngineAfterRealCurrentItemFailureOffline() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        let oldSession = player.systemSession.session, oldCommands = player.systemSession.commands
        let invalid = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { player.stop(); try? FileManager.default.removeItem(at: invalid) }
        try Data(repeating: 0, count: 8192).write(to: invalid)
        let next = try XCTUnwrap(player.cache.completedMedia(2)), file = try XCTUnwrap(player.cache.file(for: next))
        await transport.setNetworkUnavailable(true)
        // Install a real failed AVFoundation item without changing the last
        // authenticated current/next queue. Its untracked identity prevents
        // automatic recovery from replacing it before explicit Next is tested.
        let failed = AVPlayerItem(url: invalid), engine = player.player
        engine.removeAllItems(); engine.insert(failed, after: nil); engine.play()
        for _ in 0..<400 where failed.status != .failed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(failed.status, .failed, "Use an actual media-open failure rather than a synthetic status flag")
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.player === engine, "A failed current item must receive a fresh playback engine")
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertFalse(player.systemSession.session === oldSession)
        XCTAssertEqual(player.systemSession.session.players.count, 1)
        XCTAssertTrue(player.systemSession.session.players.first === player.player,
                      "Native controls must follow the engine that now owns cached audio")
        XCTAssertFalse(player.systemSession.commands === oldCommands)
        XCTAssertFalse(oldCommands.playCommand.isEnabled)
        XCTAssertFalse(oldCommands.pauseCommand.isEnabled)
        XCTAssertFalse(oldCommands.nextTrackCommand.isEnabled)
        XCTAssertTrue(player.systemSession.commands.nextTrackCommand.isEnabled)
        XCTAssertTrue(player.systemSession.commands.previousTrackCommand.isEnabled)
    }

    @MainActor func testDeniedRecoveryManifestCannotBeHiddenByCacheCompletedDuringItsAwait() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releaseCurrentManifest() } }
        let saved = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(saved.items.first { $0.trackId == 1 })
        player.cache.invalidate(1)
        await transport.holdCurrentManifest()
        player.recoverServerRoute()
        for _ in 0..<300 { if await transport.currentManifestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.currentManifestWaiting
        XCTAssertTrue(held)
        await player.cache.fill(saved, api: player.api)
        XCTAssertNotNil(player.cache.file(for: media), "Make local media ready before the held denial returns")
        await transport.setManifestDenied(true); await transport.releaseCurrentManifest()
        for _ in 0..<500 where player.recovering { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.recovering)
        XCTAssertEqual(player.player.rate, 0, "A confirmed account denial must stop local output")
        XCTAssertFalse(player.showsPauseControl)
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0, "The denied account cannot regain offline playback from retained bytes")
    }

    @MainActor func testIdentityRejectedRecoveryCannotResumeOfflineFromCompletedAudio() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releaseCurrentManifest() } }
        let saved = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(saved.items.first { $0.trackId == 1 })
        player.cache.invalidate(1)
        await transport.holdCurrentManifest()
        player.recoverServerRoute()
        for _ in 0..<300 { if await transport.currentManifestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.currentManifestWaiting
        XCTAssertTrue(held)
        await player.cache.fill(saved, api: player.api)
        let file = try XCTUnwrap(player.cache.file(for: media))
        await transport.setManifestFailure(.serverChanged); await transport.releaseCurrentManifest()
        for _ in 0..<500 where player.recovering { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.recovering)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.cache.file(for: media), file, "An identity rejection is not evidence of damaged cached bytes")
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0, "Explicit Resume must not clear a confirmed server-identity rejection")
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testRecoveryQueueConflictBlocksCachedResumeUntilCanonicalReadCompletes() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releaseCurrentManifest(); await transport.releaseStateRequests() } }
        let saved = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(saved.items.first { $0.trackId == 1 })
        player.cache.invalidate(1)
        await transport.holdCurrentManifest()
        player.recoverServerRoute()
        for _ in 0..<300 { if await transport.currentManifestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let manifestHeld = await transport.currentManifestWaiting
        XCTAssertTrue(manifestHeld)
        await player.cache.fill(saved, api: player.api)
        XCTAssertNotNil(player.cache.file(for: media))
        await transport.holdStateRequests()
        await transport.setManifestFailure(.rejected(status: 409, code: "playback_changed", message: "Playback changed."))
        await transport.releaseCurrentManifest()
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let verificationHeld = await transport.stateRequestWaiting
        XCTAssertTrue(verificationHeld, "The conflict must enter an actual canonical playback-state read")
        XCTAssertEqual(player.player.rate, 0)
        let resume = Task { await player.send("resume") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0, "The cached file must not bypass a known queue conflict while verification is held")
        resume.cancel()
        await transport.releaseStateRequests(); await resume.value
    }

    @MainActor func testRecoveryUsesReplacementCacheAtSamePositionWithoutQueueAdvance() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        player.player.pause()
        await player.player.seek(to: CMTime(seconds: 75, preferredTimescale: 600))
        let old = try XCTUnwrap(player.player.currentItem)
        // A fresh completed cache entry can rescue an older unusable asset.
        player.cache.invalidate(1)
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        await player.cache.fill(manifest, api: player.api)
        await transport.failMedia(true)
        player.recoverServerRoute()
        for _ in 0..<150 where player.recovering { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertNil(player.message)
        XCTAssertFalse(player.player.currentItem === old)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertEqual(player.player.currentTime().seconds, 75, accuracy: 2)
        let nextWaiting = await transport.nextWaiting
        XCTAssertFalse(nextWaiting)
    }

    @MainActor func testRecoveryExhaustsAndPauseCancelsRetryWithoutAutoplay() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        // Exhaustion is meaningful only when no usable complete local file can
        // rescue this current occurrence. Healthy cached recovery is covered above.
        player.cache.invalidate(1)
        await transport.failMedia(true)
        player.recoverServerRoute()
        for _ in 0..<250 where !player.playbackFailed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        await player.reconcile()
        let observations = await transport.observations
        XCTAssertEqual(observations.last?.observed, "failed")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        player.retry()
        for _ in 0..<100 where !player.recovering { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.recovering)
        await player.send("pause")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testConnectionReturnRetriesExhaustedRecoveryButPausePreventsRestart() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        player.cache.invalidate(1)
        await transport.failMedia(true)
        player.recoverServerRoute()
        for _ in 0..<500 where !player.playbackFailed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackFailed)
        player.resumeRecoveryAfterConnection()
        XCTAssertFalse(player.recovering, "Retry cycles must be spaced out")
        player.resumeRecoveryAfterConnection(now: ProcessInfo.processInfo.systemUptime + 20)
        XCTAssertTrue(player.recovering, "A working connection should allow recovery without a user tap")
        await player.send("pause")
        player.resumeRecoveryAfterConnection(now: ProcessInfo.processInfo.systemUptime + 60)
        XCTAssertFalse(player.recovering)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testPauseTakesEffectWhileNextCommandAwaitsServer() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        let next = Task { await player.send("next") }
        for _ in 0..<100 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await player.send("pause")
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        await transport.releaseNext()
        await next.value
        for _ in 0..<100 where player.state?.playing != false { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(player.state?.playing ?? true)
        for _ in 0..<100 where player.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(player.busy, "A pause must not cancel matching preparation and leave its spinner stuck")
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testConfirmedHistoryRefreshesOncePerPlayAndMediaResetRequiresUser() async throws {
        var refreshes = 0
        let (player, _) = try await fixture(onHistoryRecorded: { refreshes += 1 })
        defer { player.stop() }
        // KVO can already have a heartbeat in flight. A concurrent reconcile
        // intentionally coalesces, so wait for its acknowledgement, not just rate.
        for _ in 0..<100 where refreshes == 0 {
            await player.reconcile()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(refreshes, 1)
        await player.reconcile(); await player.reconcile()
        XCTAssertEqual(refreshes, 1)
        let oldEngine = player.player
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        XCTAssertFalse(player.player === oldEngine)
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.showsPauseControl)
        await player.reconcile()
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testMediaServiceResetRebindsNativeSessionAndRepublishesSameSongOnOfflineResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        for _ in 0..<400 {
            if player.systemSession.info?[MPMediaItemPropertyTitle] as? String != nil,
               player.systemSession.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let title = try XCTUnwrap(player.systemSession.info?[MPMediaItemPropertyTitle] as? String)
        XCTAssertEqual(player.systemSession.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        let oldEngine = player.player, oldSession = player.systemSession.session, oldCommands = player.systemSession.commands
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        let occurrence = player.state?.playId
        await transport.setNetworkUnavailable(true)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        XCTAssertFalse(player.player === oldEngine)
        XCTAssertFalse(player.systemSession.session === oldSession)
        XCTAssertTrue(player.systemSession.session.players.first === player.player)
        XCTAssertEqual(player.systemSession.session.players.count, 1)
        XCTAssertFalse(player.systemSession.commands === oldCommands)
        XCTAssertFalse(oldCommands.playCommand.isEnabled)
        XCTAssertFalse(oldCommands.pauseCommand.isEnabled)
        XCTAssertFalse(oldCommands.nextTrackCommand.isEnabled)
        XCTAssertNil(oldSession.nowPlayingInfoCenter.nowPlayingInfo)
        XCTAssertEqual(player.player.rate, 0, "A media reset must not autoplay without fresh user intent")
        XCTAssertFalse(player.showsPauseControl)
        await player.send("resume")
        for _ in 0..<600 where !player.playbackProgressConfirmed || player.player.currentTime().seconds <= 0.1 {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.1)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertEqual(player.state?.playId, occurrence)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertEqual(player.systemSession.info?[MPMediaItemPropertyTitle] as? String, title)
        XCTAssertEqual(player.systemSession.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1,
                       "Same-song recovery must publish into the new native session despite the old metadata gate")
        XCTAssertTrue(player.systemSession.commands.nextTrackCommand.isEnabled)
        XCTAssertTrue(player.systemSession.commands.previousTrackCommand.isEnabled)
    }

    @MainActor func testWallClockWatchdogRecoversNearEndWithoutSkippingAndIgnoresUserPause() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        player.player.pause()
        await player.player.seek(to: CMTime(seconds: 177, preferredTimescale: 600))
        // First sample establishes progress; then elapsed wall time detects no progress.
        let now = ProcessInfo.processInfo.systemUptime
        player.checkPlaybackProgress(now: now)
        player.checkPlaybackProgress(now: now + 9)
        XCTAssertTrue(player.recovering)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let nextWaiting = await transport.nextWaiting
        XCTAssertFalse(nextWaiting)
        await player.send("pause")
        player.checkPlaybackProgress(now: now + 100)
        XCTAssertFalse(player.recovering)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testLateRecoveryResponseCannotReclaimAnotherDeviceOutput() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        player.cache.invalidate(1)
        XCTAssertNil(player.cache.completedMedia(1), "This regression needs an actual server recovery await")
        await transport.delayMedia()
        player.recoverServerRoute()
        for _ in 0..<100 { if await transport.mediaWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.mediaWaiting
        XCTAssertTrue(waiting)
        await transport.setOwner("other-device")
        await player.reconcile(report: false)
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(player.ownsOutput)
        XCTAssertFalse(player.recovering)
        XCTAssertTrue(player.player.items().isEmpty)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testHungMediaRequestHitsDeadlineAndLateReplyCannotRestartPlayback() async throws {
        let (player, transport) = try await fixture()
        defer { player.stop() }
        player.cache.invalidate(1)
        XCTAssertNil(player.cache.completedMedia(1), "A healthy local file would correctly avoid the hung server request")
        await transport.delayMedia()
        player.recoverServerRoute()
        for _ in 0..<340 where !player.playbackFailed { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(player.playbackFailed)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testQueuedHistoryRefreshCannotRepopulateClearedAccountLibrary() async throws {
        let (player, _) = try await fixture()
        defer { player.stop() }
        let library = LibraryStore(api: player.api)
        library.scheduleRefresh()
        library.clear()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(library.overview)
        XCTAssertNil(library.updated)
        library.scheduleRefresh()
        for _ in 0..<100 where library.overview == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.overview)
    }

    @MainActor func testAudioCacheRetainsCurrentAndThreeUpcomingFiles() async throws {
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let items = (1...5).map { id in
            ["track_id": id, "profile": "original", "state": "ready", "size_bytes": 4,
             "mime_type": "audio/mpeg", "url": "/api/v1/stream/\(id)"] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1, "retry_after_seconds": 1, "items": items])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(Manifest.self, from: data)
        let cache = AudioCache(download: { url in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data([1, 2, 3, 4]).write(to: file)
            return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.items.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(cache.downloadedBytes, 16)
        for item in manifest.items.prefix(4) { XCTAssertNotNil(cache.file(for: item)) }
        XCTAssertNil(cache.file(for: manifest.items[4]))
    }

    @MainActor func testCacheRejectsTruncatedFile() async throws {
        let (player, _) = try await fixture()
        defer { player.stop() }
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        let media = try XCTUnwrap(manifest.items.first)
        let file = try XCTUnwrap(player.cache.file(for: media))
        try Data([0]).write(to: file)
        XCTAssertNil(player.cache.file(for: media))
    }

}

final class MusicStartupRecoveryTests: XCTestCase {
    @MainActor func testExplicitCachedNextCanReplaceUnknownCurrentItemWhileOffline() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        let oldSession = player.systemSession.session, oldCommands = player.systemSession.commands
        let first = try XCTUnwrap(player.player.currentItem)
        XCTAssertEqual(first.status, .unknown, "The real accepted HTTP request must still be waiting for headers")
        let media = try XCTUnwrap(player.cache.completedMedia(2)), next = try XCTUnwrap(player.cache.file(for: media))
        await transport.setNetworkUnavailable(true)
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.playbackProgressConfirmed, "An unknown current item does not invalidate a witnessed complete successor")
        XCTAssertFalse(player.player.currentItem === first)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, next)
        XCTAssertNotNil(player.cache.file(for: media))
        XCTAssertFalse(player.systemSession.session === oldSession)
        XCTAssertEqual(player.systemSession.session.players.count, 1)
        XCTAssertTrue(player.systemSession.session.players.first === player.player)
        XCTAssertFalse(player.systemSession.commands === oldCommands)
        XCTAssertFalse(oldCommands.playCommand.isEnabled)
        XCTAssertFalse(oldCommands.pauseCommand.isEnabled)
        XCTAssertFalse(oldCommands.nextTrackCommand.isEnabled)
        XCTAssertTrue(player.systemSession.commands.nextTrackCommand.isEnabled)
        XCTAssertTrue(player.systemSession.commands.previousTrackCommand.isEnabled)
    }

    override func setUp() { super.setUp(); executionTimeAllowance = 60 }

    @MainActor func testPreparationDeadlineRecordsOpeningFailureBeforeCancellingUnknownItem() async throws {
        let since = Date().timeIntervalSince1970
        let gate = PreparationDeadlineGate()
        let (player, transport, server) = try await startup(waitForPreparationDeadline: { try await gate.wait() })
        defer { player.stop(); server.stop() }
        XCTAssertEqual(player.player.currentItem?.status, .unknown)
        await gate.expire()
        for _ in 0..<200 where !player.playbackFailed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.busy)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertEqual(player.player.rate, 0)
        let next = await transport.nextRequests, resumes = await transport.resumeRequests
        XCTAssertEqual(next, 0)
        XCTAssertEqual(resumes, 1, "Deadline diagnostics must not replay the accepted Play")
        let export = try await PlaybackDiagnostics.writer.export()
        let report = try String(contentsOf: export, encoding: .utf8)
        let recent = report.split(separator: "\n").filter {
            ($0.split(separator: " ").first.flatMap { Double($0) } ?? 0) >= since
        }
        XCTAssertTrue(recent.contains { $0.contains("preparation-failed stage=stream-open reason=preparation-timeout") })
        XCTAssertTrue(recent.contains { $0.contains("playback-boundary reason=preparation-timeout") && $0.contains("status=0") })
    }

    @MainActor func testUncachedRecoveryAlsoRequestsOnlyCurrentMedia() async throws {
        let audio = try UITestAudiobookAudio.make(seconds: 180)
        defer { try? FileManager.default.removeItem(at: audio) }
        let (player, transport, server) = try await startup(recoveryFile: audio)
        defer { player.stop(); server.stop() }
        // Force the recovery to obtain a server grant rather than reuse the
        // fixture's warm cache; the first item is a real silent HTTP request.
        player.cache.reset()
        await transport.honorCurrentOnlyStartup()
        for _ in 0..<750 {
            if player.isPlaying, !player.recovering, player.player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05)
        let hints = await transport.currentOnlyHints
        XCTAssertGreaterThanOrEqual(hints.count, 3)
        XCTAssertEqual(Array(hints.prefix(3)), [false, true, true], "Warmup, initial open and uncached recovery must not request future work")
        let next = await transport.nextRequests, resumes = await transport.resumeRequests
        XCTAssertEqual(next, 0)
        XCTAssertEqual(resumes, 1)
    }

    func testPlayerTransferUnknownIsDistinctFromAnObservedZeroByteTransfer() {
        let absent = PlaybackTransferObservation(bytes: nil, transferDuration: nil, playhead: .nan, ranges: [])
        XCTAssertEqual(absent.fields, "access-log=false transferred=-1 transfer-ms=-1 buffered-seconds=-1.0")
        let unknown = PlaybackTransferObservation(bytes: -1, transferDuration: -1, playhead: 0, ranges: [])
        XCTAssertTrue(unknown.accessLog)
        XCTAssertEqual(unknown.transferred, -1)
        XCTAssertEqual(unknown.transferMilliseconds, -1)
        let zero = PlaybackTransferObservation(bytes: 0, transferDuration: 0, playhead: 0, ranges: [])
        XCTAssertTrue(zero.accessLog)
        XCTAssertEqual(zero.transferred, 0)
        XCTAssertEqual(zero.transferMilliseconds, 0)
    }

    func testPlayerBufferCoverageStopsAtFirstGapInsteadOfReportingLastLoadedEnd() {
        func range(_ start: Double, _ duration: Double) -> CMTimeRange {
            CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1_000), duration: CMTime(seconds: duration, preferredTimescale: 1_000))
        }
        let snapshot = PlaybackTransferObservation(bytes: 128_000, transferDuration: 0.25, playhead: 1,
            ranges: [range(10, 20), range(2, 2), range(0, 2), range(1, 1)])
        XCTAssertEqual(snapshot.bufferedSeconds, 3, "Overlap/adjacency may extend coverage; the gap at4s must stop it")
        XCTAssertEqual(snapshot.transferred, 128_000)
        XCTAssertEqual(snapshot.transferMilliseconds, 250)
        let inGap = PlaybackTransferObservation(bytes: nil, transferDuration: nil, playhead: 5, ranges: [range(0, 4), range(10, 20)])
        XCTAssertEqual(inGap.bufferedSeconds, 0, "Later downloaded media cannot play from the current gap")
        XCTAssertFalse(inGap.accessLog)
    }

    func testPlayerTransferSnapshotBoundsRangeWorkAndInvalidNumericValues() {
        let distant = CMTimeRange(start: CMTime(seconds: 100, preferredTimescale: 1_000), duration: CMTime(seconds: 1, preferredTimescale: 1_000))
        let covering = CMTimeRange(start: .zero, duration: CMTime(seconds: 100_000, preferredTimescale: 1_000))
        let bounded = PlaybackTransferObservation(bytes: .max, transferDuration: .greatestFiniteMagnitude, playhead: 0,
            ranges: Array(repeating: distant, count: 32) + [covering])
        XCTAssertEqual(bounded.transferred, 1_000_000_000_000)
        XCTAssertEqual(bounded.transferMilliseconds, 86_400_000)
        XCTAssertEqual(bounded.bufferedSeconds, 0, "Do not examine unbounded framework ranges")
        let invalid = PlaybackTransferObservation(bytes: -10, transferDuration: .nan, playhead: 0,
            ranges: [CMTimeRange(start: .invalid, duration: .positiveInfinity)])
        XCTAssertEqual(invalid.transferred, -1)
        XCTAssertEqual(invalid.transferMilliseconds, -1)
        XCTAssertEqual(invalid.bufferedSeconds, 0)
    }

    func testRecoveryCausePreservesAVFoundationCategoryWithoutSensitiveErrorDetails() {
        let underlying = NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue,
                                 userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://private.invalid/secret")!])
        let mediaError = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                                 userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: "private media title"])
        let failure = PlaybackFailure(reason: .itemFailed, underlying: mediaError)
        let fields = PlaybackFailure.fields(failure)
        XCTAssertEqual(fields, "reason=item-failed domain=AVFoundationErrorDomain code=-11800 underlying-domain=NSURLErrorDomain underlying-code=-1001")
        XCTAssertFalse(fields.contains("private"))
        XCTAssertFalse(fields.contains("secret"))
        XCTAssertNotEqual(fields, PlaybackFailure(reason: .progressTimeout).fields,
                          "A ready item with no progress is not an AVFoundation failure")
        XCTAssertNotEqual(fields, PlaybackFailure(reason: .itemReplaced).fields,
                          "Replacing an item must not be reported as its media failing")
    }

    @MainActor private func startup(position: Double = 0, stallRecovery: Bool = false, recordItemURL: ((URL) -> Void)? = nil, audioSession: (any PlaybackAudioSession)? = nil, waitForPreparationDeadline: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(30)) }, recoveryFile: URL? = nil) async throws -> (PlaybackCoordinator, CallResumeTransitionTransport, SilentMediaConnection) {
        let server = try SilentMediaConnection()
        for _ in 0..<200 where server.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port)
        let transport = CallResumeTransitionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let bytes = UITestAudiobookAudio.data(seconds: 180)
        await transport.setSize(bytes.count)
        await transport.setPosition(position)
        let cache = AudioCache(download: { url in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try bytes.write(to: file)
            return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        var first = true
        let player = PlaybackCoordinator(api: api, audioSession: audioSession ?? UITestAudioSession(), cache: cache, makePlayerItem: { url in
            recordItemURL?(url)
            // A real accepted HTTP request with no response keeps AVPlayer's
            // first item unknown, matching the reported readiness timeout.
            if first || stallRecovery {
                first = false
                return AVPlayerItem(url: URL(string: "http://127.0.0.1:\(port)/first.wav")!)
            }
            return AVPlayerItem(url: recoveryFile ?? url)
        }, waitForPreparationDeadline: waitForPreparationDeadline)
        await transport.setOwner(player.deviceId)
        let manifest = try await api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        await cache.fill(manifest, api: api)
        await player.send("resume")
        for _ in 0..<200 where server.requests == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(server.requests, 0, "The fixture must exercise an actual pending media request")
        XCTAssertEqual(player.player.currentItem?.status, .unknown)
        return (player, transport, server)
    }

    @MainActor private func waitForRecovery(_ player: PlaybackCoordinator, transport: CallResumeTransitionTransport) async throws {
        for _ in 0..<650 {
            if await transport.mediaWaiting { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waiting = await transport.mediaWaiting
        XCTAssertTrue(waiting, "An initial readiness timeout must begin recovery without a Retry tap")
        XCTAssertTrue(player.recovering)
    }

    @MainActor func testInitialReadinessTimeoutRecoversSameSongWithoutRetryOrQueueAdvance() async throws {
        let diagnosticStart = Date().timeIntervalSince1970
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        let first = try XCTUnwrap(player.player.currentItem)
        let playID = player.state?.playId
        for _ in 0..<750 {
            if player.isPlaying, !player.recovering, player.player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if !player.isPlaying { try await printStartupDiagnostics(player) }
        XCTAssertTrue(player.isPlaying, "A stalled first item must recover without manual Retry")
        XCTAssertFalse(player.playbackFailed)
        XCTAssertFalse(player.busy)
        XCTAssertFalse(player.recovering)
        XCTAssertNil(player.message)
        XCTAssertFalse(player.player.currentItem === first)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05, "A Playing flag alone does not prove recovery")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertEqual(player.state?.playId, playID)
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 0)
        let resumeRequests = await transport.resumeRequests
        XCTAssertEqual(resumeRequests, 1, "Media recovery must not replay the accepted control command")
        let export = try await PlaybackDiagnostics.writer.export()
        let report = try String(contentsOf: export, encoding: .utf8)
        let readinessEvents = report.split(separator: "\n").filter { line in
            guard let stamp = line.split(separator: " ").first.flatMap({ Double($0) }), stamp >= diagnosticStart else { return false }
            return line.contains("playback-boundary reason=readiness-timeout")
        }
        XCTAssertFalse(readinessEvents.isEmpty, "This silent HTTP item must report readiness failure, rather than reusing a prior test's event or an opaque Swift error")
    }

    @MainActor func testReplacedCachedRecoveryKeepsCacheUsableAndDoesNotPauseOrRetryReplacement() async throws {
        var requestedURLs: [URL] = []
        let (player, _, server) = try await startup(stallRecovery: true, recordItemURL: { requestedURLs.append($0) })
        defer { player.stop(); server.stop() }
        // Inspect the requested current item without admitting speculative
        // lookahead behind a deliberately stalled playback-priority barrier.
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 })
        let cachedFile = try XCTUnwrap(player.cache.file(for: media))
        let first = try XCTUnwrap(player.player.currentItem)
        for _ in 0..<650 where !player.recovering || player.player.currentItem === first {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(player.recovering)
        XCTAssertFalse(player.player.currentItem === first, "The test must reach the actual recovery readiness wait")
        XCTAssertEqual(requestedURLs.count, 2)
        XCTAssertEqual(requestedURLs.last, cachedFile, "Hold readiness for the actual cached recovery branch")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try UITestAudiobookAudio.data(seconds: 10).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let replacement = AVPlayerItem(url: file)
        player.player.removeAllItems(); player.player.insert(replacement, after: nil)
        player.player.play()
        // Longer than retry backoff: stale recovery must neither pause the new
        // item nor install another item, and must retire its pending deadline.
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertTrue(player.player.currentItem === replacement)
        XCTAssertFalse(player.recovering)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual(requestedURLs.count, 2, "Cancelled cached recovery must not start another attempt")
        XCTAssertEqual(player.cache.file(for: media), cachedFile, "Cancellation is not evidence of cache corruption")
        XCTAssertEqual(try Data(contentsOf: cachedFile), UITestAudiobookAudio.data(seconds: 180), "The cached asset must remain intact and available for reuse")
    }

    @MainActor func testThrowingActivationAfterCachedItemReplacementCannotPauseOrQuarantineNewItem() async throws {
        let audio = DelayedActivationSession()
        var requestedURLs: [URL] = []
        let (player, _, server) = try await startup(recordItemURL: { requestedURLs.append($0) }, audioSession: audio)
        defer { audio.release(); player.stop(); server.stop() }
        // Inspect the requested current item without admitting speculative
        // lookahead behind a deliberately stalled playback-priority barrier.
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 })
        let cachedFile = try XCTUnwrap(player.cache.file(for: media))
        audio.hold = true
        audio.failure = URLError(.timedOut)
        for _ in 0..<700 where !audio.waiting { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(audio.waiting, "Hold actual recovery activation after the valid local item becomes ready")
        XCTAssertTrue(player.recovering)
        XCTAssertEqual(requestedURLs.count, 2)
        XCTAssertEqual(requestedURLs.last, cachedFile)
        let replacement = AVPlayerItem(url: cachedFile)
        player.player.removeAllItems(); player.player.insert(replacement, after: nil)
        player.player.play()
        audio.release() // The obsolete activation now throws instead of returning successfully.
        audio.failure = nil // Fresh activation, if needed, is healthy.
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertTrue(player.player.currentItem === replacement)
        XCTAssertGreaterThan(player.player.currentTime().seconds, 0.05)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual(requestedURLs.count, 2)
        XCTAssertEqual(player.cache.file(for: media), cachedFile,
                       "A late activation error belongs to the old item, not the new cached playback")
        XCTAssertEqual(try Data(contentsOf: cachedFile), UITestAudiobookAudio.data(seconds: 180))
    }

    @MainActor func testPauseDuringInitialReadinessWaitCannotAutoplayOnTimeout() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        await player.send("pause")
        try await Task.sleep(for: .seconds(9))
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        let waiting = await transport.mediaWaiting
        XCTAssertFalse(waiting)
    }

    @MainActor func testInitialReadinessRecoveryPreservesTheRequestedResumePosition() async throws {
        let audio = DelayedActivationSession()
        let (player, transport, server) = try await startup(position: 37.25, audioSession: audio)
        defer { audio.release(); player.stop(); server.stop() }
        // Recovery activates only after readyAndSeek. Hold that boundary so the
        // actual seek is measured before media can advance during test scheduling.
        audio.hold = true
        for _ in 0..<750 where !audio.waiting { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(audio.waiting)
        XCTAssertTrue(player.recovering)
        let recovered = try XCTUnwrap(player.player.currentItem)
        XCTAssertEqual(recovered.status, .readyToPlay)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.player.currentTime().seconds, 37.25, accuracy: 0.1,
                       "Recovery must seek to the requested checkpoint before starting playback")
        let released = ProcessInfo.processInfo.systemUptime
        audio.release()
        for _ in 0..<750 {
            if player.isPlaying, !player.recovering, player.player.currentTime().seconds > 37.30 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if !player.isPlaying || player.player.currentTime().seconds < 37 { try await printStartupDiagnostics(player) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertNil(player.message)
        XCTAssertTrue(player.player.currentItem === recovered)
        let progress = player.player.currentTime().seconds
        let elapsed = ProcessInfo.processInfo.systemUptime - released
        XCTAssertGreaterThan(progress, 37.30)
        XCTAssertLessThanOrEqual(progress, 37.25 + elapsed + 0.25,
                                "Recovered media may advance with elapsed time, but cannot jump forward")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let requests = await transport.resumeRequests
        XCTAssertEqual(requests, 1)
        let next = await transport.nextRequests
        XCTAssertEqual(next, 0)
    }

    @MainActor func testPauseCancelsAutomaticStartupRecoveryAndIgnoresLateManifest() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        player.cache.invalidate(1)
        await transport.delayMedia()
        try await waitForRecovery(player, transport: transport)
        await player.send("pause")
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }

    @MainActor func testNewSelectionSupersedesAutomaticStartupRecovery() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        player.cache.invalidate(1)
        await transport.delayMedia()
        try await waitForRecovery(player, transport: transport)
        await transport.allowTransitionsImmediately()
        await player.send("next")
        for _ in 0..<250 where !player.isPlaying || player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(20)) }
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(200))
        if !player.isPlaying { try await printStartupDiagnostics(player) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 1, "Only the explicit Next tap may advance the queue")
    }

    @MainActor func testOtherDeviceOwnershipCancelsAutomaticStartupRecovery() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        player.cache.invalidate(1)
        await transport.delayMedia()
        try await waitForRecovery(player, transport: transport)
        await transport.setOwner("other-device")
        await player.reconcile(report: false)
        await transport.releaseMedia()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(player.ownsOutput)
        XCTAssertFalse(player.recovering)
        XCTAssertTrue(player.player.items().isEmpty)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testPermanentStartupFailureStopsAfterBoundedRecovery() async throws {
        let (player, transport, server) = try await startup()
        defer { player.stop(); server.stop() }
        player.cache.invalidate(1)
        await transport.failMedia(true)
        for _ in 0..<750 where !player.playbackFailed || player.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(player.playbackFailed)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.message, "Waiting for playback to reconnect. Tap Retry to try now.")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 0)
    }

    @MainActor private func printStartupDiagnostics(_ player: PlaybackCoordinator) async throws {
        let file = try await PlaybackDiagnostics.writer.export()
        let events = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").suffix(35).joined(separator: "\n")
        print("Startup fixture state: engine=\(player.player.status.rawValue) item=\(player.player.currentItem?.status.rawValue ?? -1) time=\(player.player.timeControlStatus.rawValue) recovering=\(player.recovering) busy=\(player.busy)\n\(events)")
    }
}

private final class SilentMediaConnection: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "music-startup-stall-test")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var readyPort: UInt16?
    private var count = 0
    var port: UInt16? { lock.withLock { readyPort } }
    var requests: Int { lock.withLock { count } }
    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.lock.withLock { self.readyPort = self.listener.port?.rawValue }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                guard let self, let data, !data.isEmpty else { return }
                self.lock.withLock { self.count += 1 }
            }
        }
        listener.start(queue: queue)
    }
    func stop() {
        listener.cancel()
        let all = lock.withLock { connections }
        all.forEach { $0.cancel() }
    }
}

actor CallResumeTransitionTransport: HTTPTransport {
    private var networkUnavailable = false
    private var preparingRepresentations = false
    private var unavailableRepresentations = false
    private(set) var preparingManifestResponses = 0
    func usePreparingRepresentations() { preparingRepresentations = true }
    func useUnavailableRepresentations() { unavailableRepresentations = true }
    private var accountForbidden = false
    private(set) var offlineRequests = 0
    private(set) var stateRequests = 0
    private var lastReportSequence = 0
    var serverIsPlaying: Bool { playing }
    var serverRevision: Int { revision }
    func setNetworkUnavailable(_ value: Bool) { networkUnavailable = value }
    func setAccountForbidden(_ value: Bool) { accountForbidden = value }
    private var heldHeartbeatKind: String?
    private var heartbeatWaiters: [CheckedContinuation<Void, Never>] = []
    var heartbeatWaiting: Bool { !heartbeatWaiters.isEmpty }
    func holdHeartbeat(_ observed: String) { heldHeartbeatKind = observed }
    func releaseHeartbeats() {
        let pending = heartbeatWaiters; heartbeatWaiters.removeAll()
        for item in pending { item.resume() }
    }
    private var loseHeartbeatResponse = false
    func loseOneHeartbeatResponse() { loseHeartbeatResponse = true }
    private var requestedManifestFailure: Bool?
    private var requestedFailuresRemaining = 0
    private(set) var requestedManifestFaults = 0
    func failRequestedSuccessor(preparing: Bool, attempts: Int = 1) { requestedManifestFailure = preparing; requestedFailuresRemaining = attempts }
    private var honorsCurrentOnly = false
    private(set) var currentOnlyHints: [Bool] = []
    func honorCurrentOnlyStartup() { honorsCurrentOnly = true }
    private var holdsFutureManifest = false
    private(set) var futureManifestWaiting = false
    func holdFutureManifest() { holdsFutureManifest = true }
    func releaseFutureManifest() { holdsFutureManifest = false }
    private(set) var selectedTracks: [Int] = []
    private(set) var selectedSources: [LibrarySource] = []
    private(set) var genericSourceCommands: [(String, LibrarySource?)] = []
    private var heldSelectionRejection: Int?
    private var selectionRejectionWaiter: CheckedContinuation<Void, Never>?
    var selectionRejectionWaiting: Bool { selectionRejectionWaiter != nil }
    func holdCachedSelectionRejection(_ status: Int) { heldSelectionRejection = status }
    func releaseCachedSelectionRejection() { selectionRejectionWaiter?.resume(); selectionRejectionWaiter = nil }
    private var cachedQueue: [Int]?
    private var finishedCachedQueue = false
    private var selectionReceipt: [String: Any]?
    private var selectionPayload: Data?
    private var loseSelectionResponse = false
    private(set) var cachedSelectionCommits = 0
    private var holdPauseAck = false
    private var pauseAckWaiter: CheckedContinuation<Void,Never>?
    var pauseAcknowledgementWaiting: Bool { pauseAckWaiter != nil }
    func holdPauseAcknowledgement() { holdPauseAck = true }
    func releasePauseAcknowledgement() { holdPauseAck = false; pauseAckWaiter?.resume(); pauseAckWaiter = nil }
    private(set) var cachedSelectionRequests = 0
    private(set) var acceptedCachedHistories: [[Int]] = []
    func dropCachedSelectionAcknowledgement() { loseSelectionResponse = true }
    private var context: LibrarySource?
    private var shuffled = false
    private var holdSelectionResponse = false
    private var selectionWaiter: CheckedContinuation<Void, Never>?
    var selectionResponseWaiting: Bool { selectionWaiter != nil }
    func holdCommittedSelection() { holdSelectionResponse = true }
    func releaseCommittedSelection() { holdSelectionResponse = false; selectionWaiter?.resume(); selectionWaiter = nil }
    func setContext(_ source: LibrarySource, playing: Bool, shuffled: Bool = false) {
        context = source; self.playing = playing; self.shuffled = shuffled
    }
    struct Observation: Sendable { let current: Int; let observed: String; let afterNext: Bool }
    private let fallback = UITestTransport()
    private(set) var capabilityRequests = 0
    private(set) var metadataRequestIds: Set<Int> = []
    private(set) var metadataResponseIds: Set<Int> = []
    private(set) var nextRequests = 0
    private(set) var resumeRequests = 0
    private var holdMetadata = false
    private var pendingMetadata: CheckedContinuation<Void, Never>?
    private(set) var metadataWaiting = false
    func delayMetadata() { holdMetadata = true }
    func releaseMetadata() { pendingMetadata?.resume(); pendingMetadata = nil }
    func advanceExternally() { current = 2; revision += 1 }
    private var owner = ""
    private var handlesDownloadedReconciliation = false
    private var downloadedReceipt: [String: Any]?
    private(set) var downloadedRegistrationCount = 0
    func enableDownloadedReconciliation() { handlesDownloadedReconciliation = true }
    private var size = 0
    private var current = 1
    private var windowSize = 2
    private var rollingWindow = false
    private var extendedManifest = false
    func useExtendedManifest() { extendedManifest = true }
    private var removeAcknowledgedUpcoming = false
    func useRollingWindow() { rollingWindow = true }
    func removeUpcomingOnAcknowledgement() { removeAcknowledgedUpcoming = true }
    private var immediateTransitions = false
    private var rejectedTransitions = false
    private var previewRejections = 0
    private var previewRevision = 0
    func rejectNextForPreviewRefill(times: Int) { previewRejections = times }
    private var conflictingAuthority: (current: Int, revision: Int, owner: String?, playing: Bool, committed: Bool)?
    func conflictNextWithAuthority(current: Int, revision: Int, owner: String? = nil, playing: Bool = true, committed: Bool = true) {
        conflictingAuthority = (current, revision, owner, playing, committed)
    }
    func setWindowSize(_ value: Int) { windowSize = value }
    func allowTransitionsImmediately() { immediateTransitions = true }
    func rejectTransitions() { rejectedTransitions = true }
    private var positionSeconds = 0.0
    private var seekTargetSeconds = 0.0
    private var seekCounter = 0
    private var playOverride: Int?
    private(set) var seekCommands: [Double] = []
    private var returnsFreshPoll = false
    func delayFreshPoll() { returnsFreshPoll = true; delayOnePoll = true }
    func replaceSameTrackPlay() { revision += 1; playOverride = (playOverride ?? current) + 100 }
    private var holdsCurrentManifest = false
    private(set) var currentManifestWaiting = false
    private var manifestDenied = false
    private var manifestFailure: APIError?
    func setManifestFailure(_ value: APIError?) { manifestFailure = value }
    func setManifestDenied(_ value: Bool) { manifestDenied = value }
    func holdCurrentManifest() { holdsCurrentManifest = true }
    func releaseCurrentManifest() { holdsCurrentManifest = false }
    func setPosition(_ seconds: Double) { positionSeconds = seconds }
    private var revision = 1
    private var playing = true
    private var delayOnePoll = false
    private var holdAllStateRequests = false
    private var heldStateRequests: [CheckedContinuation<Void, Never>] = []
    var stateRequestWaiting: Bool { !heldStateRequests.isEmpty }
    func holdStateRequests() { holdAllStateRequests = true }
    func releaseStateRequests() {
        holdAllStateRequests = false
        let requests = heldStateRequests; heldStateRequests.removeAll()
        for request in requests { request.resume() }
    }
    private var delayOneMedia = false
    private var pendingMedia: CheckedContinuation<Void, Never>?
    private(set) var mediaWaiting = false
    func delayMedia() { delayOneMedia = true }
    func releaseMedia() { pendingMedia?.resume(); pendingMedia = nil }
    private var failNextManifest = false
    private(set) var transientManifestFailures = 0
    func failOneNextManifest() { failNextManifest = true }
    private var failingMedia = false
    func failMedia(_ value: Bool) { failingMedia = value }
    private var failingTransitions = false
    private var loseNextAck = false
    private var lastTransition: String?
    private(set) var nextCommits = 0
    private(set) var transitionIds: [String] = []
    func dropNextAcknowledgement() { loseNextAck = true }
    func failTransitions(_ value: Bool) { failingTransitions = value }
    private var pendingPoll: CheckedContinuation<Void, Never>?
    private var pendingNext: CheckedContinuation<Void, Never>?
    private var restoreAudio: (@Sendable () async -> Void)?
    func restoreAudioOnAcknowledgement(_ action: @escaping @Sendable () async -> Void) { restoreAudio = action }
    private(set) var pollWaiting = false
    private(set) var nextWaiting = false
    private(set) var observations: [Observation] = []
    private var heartbeatUpcoming: [Int]?
    func overrideHeartbeatUpcoming(_ ids: [Int]?) { heartbeatUpcoming = ids }
    func setOwner(_ value: String) { owner = value }
    func setSize(_ value: Int) { size = value }
    func delayPoll() { delayOnePoll = true }
    func releasePoll() { pendingPoll?.resume(); pendingPoll = nil }
    func releaseNext() { pendingNext?.resume(); pendingNext = nil }
    private func state(upcoming: [Int]? = nil) throws -> HTTPResult {
        HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: [
            "partial": false, "current_track_id": finishedCachedQueue ? NSNull() : current as Any, "position_seconds": positionSeconds,
            "server_time": revision + previewRevision, "queue_revision": revision + previewRevision, "owner_device_id": owner,
            "owner_epoch": 1, "intent": revision, "playing": playing, "observed": "playing",
            "seek_target_seconds": seekTargetSeconds, "seek_intent": current + seekCounter, "play_id": playOverride ?? current,
            "last_transition_id": lastTransition as Any? ?? NSNull(),
            "cached_playback_receipt": selectionReceipt as Any? ?? NSNull(),
            "downloaded_playback_receipt": downloadedReceipt as Any? ?? NSNull(),
            "context": context.map { ["kind": $0.kind, "id": $0.id, "name": "Fixture collection"] } as Any? ?? NSNull(),
            "shuffle": shuffled,
            "upcoming_track_ids": upcoming ?? cachedQueue.map { Array($0.prefix(3)) } ?? (removeAcknowledgedUpcoming && nextCommits > 0 ? [] : current < windowSize ? Array((current + 1)...min(windowSize, rollingWindow ? current + 3 : windowSize)) : [])
        ] as [String: Any]))
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if networkUnavailable { offlineRequests += 1; throw URLError(.notConnectedToInternet) }
        let path = request.url!.path
        if handlesDownloadedReconciliation, path.hasSuffix("/native/music-downloads/playback"), request.httpMethod == "POST" {
            let input = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            let expected = input["expected"] as! [String: Any]
            let before = try JSONSerialization.jsonObject(with: state().data) as! [String: Any]
            let keys = ["owner_device_id", "owner_epoch", "queue_revision", "current_track_id", "intent", "play_id", "playing"]
            let matched = keys.allSatisfy { key in
                guard let lhs = expected[key] as? NSObject, let rhs = before[key] as? NSObject else { return false }
                return lhs.isEqual(rhs)
            }
            guard matched else { return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_conflict","message":"Playback changed."}}"#.utf8)) }
            let ids = input["ids"] as! [Int]
            current = ids[0]; owner = input["device_id"] as! String; revision += 1
            playing = input["playing"] as! Bool; positionSeconds = input["position_seconds"] as! Double
            context = LibrarySource(kind: "downloads", id: input["collection_id"] as! String)
            cachedQueue = Array(ids.dropFirst())
            downloadedReceipt = ["id": input["operation_id"] as! String, "track_ids": ids]
            downloadedRegistrationCount += 1
            return try state()
        }
        if path.hasPrefix("/api/v1/tracks/"), let id = Int(request.url!.lastPathComponent) { metadataRequestIds.insert(id) }
        if path.hasSuffix("/native/playback"), request.httpMethod != "POST" { stateRequests += 1 }
        if accountForbidden, path.hasSuffix("/native/playback") {
            return HTTPResult(status: 403, data: Data(#"{"error":{"code":"account_disabled","message":"Account unavailable."}}"#.utf8))
        }
        if path.hasSuffix("/capabilities") {
            capabilityRequests += 1
            let response = try await fallback.send(request)
            var value = try JSONSerialization.jsonObject(with: response.data) as! [String: Any]
            value["features"] = (value["features"] as? [String] ?? []) + ["cached_playback_v1"]
            return HTTPResult(status: response.status, data: try JSONSerialization.data(withJSONObject: value))
        }
        if path.hasSuffix("/native/playback") {
            if request.httpMethod == "POST", let body = request.httpBody,
               let value = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                let action = value["action"] as? String
                if action == "play", let operation = value["cached_transition_id"] as? String,
                   let prefix = value["cached_prefix_ids"] as? [Int], let target = prefix.first {
                    cachedSelectionRequests += 1
                    if let status = heldSelectionRejection {
                        heldSelectionRejection = nil
                        await withCheckedContinuation { selectionRejectionWaiter = $0 }
                        return HTTPResult(status: status, data: Data(#"{"error":{"code":"not_found","message":"Source no longer available"}}"#.utf8))
                    }
                    let payload = try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
                    if selectionReceipt?["id"] as? String == operation {
                        guard payload == selectionPayload else { return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_changed","message":"Changed selection"}}"#.utf8)) }
                        return try state()
                    }
                    guard value["device_id"] as? String == owner, value["owner_epoch"] as? Int == 1,
                          value["expected_revision"] as? Int == revision, value["expected_intent"] as? Int == revision,
                          value["expected_current"] as? Int == current, value["expected_play_id"] as? Int == (playOverride ?? current) else {
                        return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_changed","message":"Changed selection"}}"#.utf8))
                    }
                    playOverride = (playOverride ?? current) + 1
                    seekCounter = current + seekCounter + 1 - target
                    current = target; finishedCachedQueue = false; revision += 1; playing = true; positionSeconds = 0; seekTargetSeconds = 0
                    cachedQueue = Array(prefix.dropFirst()); lastTransition = operation
                    if let source = value["source"] as? [String: String], let kind = source["kind"], let id = source["id"] {
                        let selected = LibrarySource(kind: kind, id: id)
                        context = selected; selectedSources.append(selected)
                    } else { context = nil }
                    selectedTracks.append(target)
                    shuffled = value["shuffle"] as? Bool ?? false
                    selectionReceipt = ["id": operation, "prefix_ids": prefix, "owner_epoch": 1,
                        "queue_revision": revision, "current_track_id": current, "intent": revision, "play_id": playOverride!]
                    selectionPayload = payload; cachedSelectionCommits += 1
                    acceptedCachedHistories.append(value["cached_history_ids"] as? [Int] ?? [])
                    if holdSelectionResponse { await withCheckedContinuation { selectionWaiter = $0 } }
                    if loseSelectionResponse { loseSelectionResponse = false; throw URLError(.networkConnectionLost) }
                    return try state()
                }
                if action == "resume" { resumeRequests += 1 }
                if action == "seek" {
                    let target = value["position"] as? Double ?? 0
                    let expectedCurrent = value["expected_current"] as? Int
                    let expectedRevision = value["expected_revision"] as? Int
                    seekCommands.append(target)
                    if expectedCurrent != current || expectedRevision != revision {
                        return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_changed","message":"Playback changed"}}"#.utf8))
                    }
                    seekTargetSeconds = target; positionSeconds = target; seekCounter += 1; revision += 1
                }
                if let action, ["resume", "shuffle"].contains(action) { genericSourceCommands.append((action, context)) }
                if action == "next" {
                    nextRequests += 1
                    if let id = value["transition_id"] as? String {
                        transitionIds.append(id)
                        if id == lastTransition { return try state() }
                    }
                    if previewRejections > 0 {
                        previewRejections -= 1; previewRevision += 1
                        return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_changed","message":"Preview refilled"}}"#.utf8))
                    }
                    let expectedCurrent = value["expected_current"] as? Int
                    let expectedRevision = value["expected_revision"] as? Int
                    let expectedEpoch = value["owner_epoch"] as? Int
                    if expectedCurrent != current || expectedRevision != revision + previewRevision || expectedEpoch != 1 {
                        return HTTPResult(status: 409, data: Data("{\"error\":{\"code\":\"playback_changed\",\"message\":\"Playback changed\"}}".utf8))
                    }
                    if let authority = conflictingAuthority {
                        conflictingAuthority = nil
                        current = authority.current; revision = authority.revision; playing = authority.playing
                        if authority.committed { lastTransition = value["transition_id"] as? String }
                        if let device = authority.owner { owner = device }
                        return HTTPResult(status: 409, data: Data("{\"error\":{\"code\":\"playback_changed\",\"message\":\"Playback changed\"}}".utf8))
                    }
                    if rejectedTransitions { return HTTPResult(status: 409, data: Data("{\"error\":{\"code\":\"playback_changed\",\"message\":\"Output changed\"}}".utf8)) }
                    if failingTransitions { throw URLError(.networkConnectionLost) }
                    nextWaiting = true
                    if !immediateTransitions { await withCheckedContinuation { pendingNext = $0 } }
                    await restoreAudio?()
                    let selectedNext = value["expected_next"] as? Int ?? (cachedQueue == nil ? 2 : cachedQueue?.first)
                    if playOverride != nil { playOverride! += 1 }
                    if let selectedNext {
                        seekCounter = current + seekCounter + 1 - selectedNext
                        current = selectedNext; playing = true
                        if cachedQueue?.first == current { cachedQueue?.removeFirst() }
                    } else { finishedCachedQueue = true; playing = false; seekCounter += 1 }
                    revision += 1; nextCommits += 1
                    lastTransition = value["transition_id"] as? String
                    if loseNextAck { loseNextAck = false; throw URLError(.networkConnectionLost) }
                } else if action == "play", value["track_id"] is Int || value["source"] is [String: Any] {
                    if let source = value["source"] as? [String: Any], let kind = source["kind"] as? String, let id = source["id"] as? String {
                        let selected = LibrarySource(kind: kind, id: id)
                        context = selected; selectedSources.append(selected)
                    }
                    if let selected = value["track_id"] as? Int { selectedTracks.append(selected); current = selected }
                    revision += 1; playing = true
                    if holdSelectionResponse { await withCheckedContinuation { selectionWaiter = $0 } }
                } else if action == "resume" { playing = true }
                else if action == "shuffle" { shuffled.toggle(); revision += 1 }
                else if action == "pause" {
                    playing = false; revision += 1
                    if holdPauseAck { await withCheckedContinuation { pauseAckWaiter = $0 } }
                }
                else if action == "heartbeat" {
                    if value["device_id"] as? String != owner || value["owner_epoch"] as? Int != 1 {
                        return HTTPResult(status: 409, data: Data(#"{"error":{"code":"playback_changed","message":"Playback moved."}}"#.utf8))
                    }
                    observations.append(Observation(current: value["expected_current"] as? Int ?? 0,
                        observed: value["observed"] as? String ?? "", afterNext: current == 2))
                    // Match Listening's real sequence/current/intent semantics;
                    // status reports do not consume a queue revision.
                    let sequence = value["report_seq"] as? Int ?? 0
                    if sequence > lastReportSequence {
                        lastReportSequence = sequence
                        if value["expected_current"] as? Int == current,
                           value["intent"] as? Int == revision {
                            if value["observed"] as? String == "playing" { playing = true }
                            if value["observed"] as? String == "paused" { playing = false }
                        }
                    }
                    let response = try state(upcoming: heartbeatUpcoming)
                    if heldHeartbeatKind == value["observed"] as? String {
                        heldHeartbeatKind = nil
                        await withCheckedContinuation { heartbeatWaiters.append($0) }
                        if accountForbidden {
                            return HTTPResult(status: 403, data: Data(#"{"error":{"code":"account_disabled","message":"Account unavailable."}}"#.utf8))
                        }
                    }
                    if loseHeartbeatResponse { loseHeartbeatResponse = false; throw URLError(.networkConnectionLost) }
                    return response
                }
            } else if holdAllStateRequests {
                let old = try state()
                await withCheckedContinuation { heldStateRequests.append($0) }
                return old
            } else if delayOnePoll {
                delayOnePoll = false
                let old = try state()
                pollWaiting = true
                await withCheckedContinuation { pendingPoll = $0 }
                if returnsFreshPoll { returnsFreshPoll = false; return try state() }
                return old
            }
            return try state()
        }
        if path.hasSuffix("/manifest") {
            if failNextManifest, current == 2 {
                failNextManifest = false; transientManifestFailures += 1
                throw URLError(.networkConnectionLost)
            }
            if delayOneMedia {
                delayOneMedia = false; mediaWaiting = true
                await withCheckedContinuation { pendingMedia = $0 }
            }
            if failingMedia { throw URLError(.notConnectedToInternet) }
            let input = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let currentOnly = input?["current_only"] as? Bool ?? false
            currentOnlyHints.append(currentOnly)
            if currentOnly && holdsCurrentManifest {
                currentManifestWaiting = true
                defer { currentManifestWaiting = false }
                while holdsCurrentManifest { try await Task.sleep(for: .milliseconds(10)) }
            }
            if !currentOnly && holdsFutureManifest {
                futureManifestWaiting = true
                defer { futureManifestWaiting = false }
                while holdsFutureManifest { try await Task.sleep(for: .milliseconds(10)) }
            }
            if manifestDenied {
                return HTTPResult(status: 403, data: Data(#"{"error":{"code":"account_disabled","message":"Account unavailable."}}"#.utf8))
            }
            if let manifestFailure { throw manifestFailure }
            var prepareRequested = false
            if current == 2, !currentOnly, requestedFailuresRemaining > 0, let preparing = requestedManifestFailure {
                requestedFailuresRemaining -= 1; requestedManifestFaults += 1
                if !preparing {
                    return HTTPResult(status: 503, data: Data(#"{"error":{"code":"playback_priority","message":"Playback has priority."}}"#.utf8),
                        retryAfterSeconds: 1, playbackPriorityDeferred: true)
                }
                prepareRequested = true
            }
            let requested = input?["window_count"] as? Int ?? 4
            let count = extendedManifest ? min(64, max(4, requested)) : 4
            let ids: [Int]
            if honorsCurrentOnly && currentOnly { ids = [current] }
            else if let cachedQueue { ids = Array(([current] + cachedQueue).prefix(count)) }
            else { ids = Array((rollingWindow ? current : 1)...min(windowSize, rollingWindow ? current + count - 1 : windowSize)) }
            if preparingRepresentations || unavailableRepresentations { preparingManifestResponses += 1 }
            let sourceRevision: Any
            if unavailableRepresentations { sourceRevision = NSNull() } else { sourceRevision = "fixture" }
            var result: [String: Any] = [
                "owner_epoch": 1, "queue_revision": revision, "retry_after_seconds": 1,
                "items": ids.map { ["track_id": $0, "profile": "original", "state": unavailableRepresentations ? "unavailable" : preparingRepresentations || (prepareRequested && $0 == 5) ? "queued" : "ready",
                    "url": "/api/v1/stream/\($0)", "mime_type": "audio/wav", "size_bytes": size, "source_revision": sourceRevision, "duration_seconds": 180] as [String: Any] }
            ]
            if extendedManifest || honorsCurrentOnly { result["window_count"] = count; result["queue_track_ids"] = ids }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: result))
        }
        if path == "/api/v1/tracks/2", holdMetadata {
            holdMetadata = false; metadataWaiting = true
            await withCheckedContinuation { pendingMetadata = $0 }
        }
        if path.hasPrefix("/api/v1/tracks/"), let id = Int(request.url!.lastPathComponent), id > 2, id <= windowSize {
            metadataResponseIds.insert(id)
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject:
                ["track": ["id": id, "title": "Fixture song \(id)", "artist": "Fixture artist", "album": "Fixture album"]]))
        }
        return try await fallback.send(request)
    }
}

@MainActor private final class GroupRouteSession: PlaybackAudioSession {
    var usesAirPlay = true
    var activations = 0
    func activate() async throws { activations += 1 }
    func deactivate() async throws {}
}

final class AudioActivationTests: XCTestCase {
    @MainActor func testSystemDeactivationInvalidatesCachedActivationWithoutStartingAudio() async throws {
        guard #available(iOS 27.0, *) else { return }
        let calls = ActivationCalls(), notifications = NotificationCenter()
        let session = SystemPlaybackAudioSession(activate:{ calls.record() }, deactivate:{}, notifications:notifications)
        try await session.activate()
        notifications.post(name:AVAudioSession.didBecomeInactiveNotification,object:nil)
        XCTAssertEqual(calls.snapshot.count,1,"A system lifecycle event must never activate audio")
        try await session.activate()
        XCTAssertEqual(calls.snapshot.count,2,"The system's deactivation invalidates an earlier successful activation")
        XCTAssertFalse(calls.snapshot.main)
    }

    @MainActor func testSystemDeactivationFencesAnActivationAlreadyInFlight() async throws {
        guard #available(iOS 27.0, *) else { return }
        let calls = ActivationCalls(), notifications = NotificationCenter()
        let gate = DispatchSemaphore(value:0)
        let session = SystemPlaybackAudioSession(activate:{
            calls.record()
            if calls.snapshot.count == 1 { _ = gate.wait(timeout:.now()+5) }
        }, deactivate:{}, notifications:notifications)
        let activation = Task { try await session.activate() }
        defer { gate.signal() }
        for _ in 0..<100 where calls.snapshot.count == 0 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(calls.snapshot.count,1)
        notifications.post(name:AVAudioSession.didBecomeInactiveNotification,object:nil)
        gate.signal()
        do { try await activation.value; XCTFail("A superseded activation cannot authorize playback") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        try await session.activate()
        XCTAssertEqual(calls.snapshot.count,2,"A fresh request must perform system activation again")
    }

    @MainActor func testActivationRunsOffMainAndReusesSessionUntilInvalidated() async throws {
        let calls = ActivationCalls()
        let session = SystemPlaybackAudioSession(activate: { calls.record() }, deactivate: {})
        try await session.activate()
        try await session.activate()
        XCTAssertEqual(calls.snapshot.count, 1)
        XCTAssertFalse(calls.snapshot.main)
        session.invalidate()
        try await session.activate()
        XCTAssertEqual(calls.snapshot.count, 2)
        try await session.deactivate()
        try await session.activate()
        XCTAssertEqual(calls.snapshot.count, 3)
    }
}
private final class ActivationCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var main = false
    func record() { lock.lock(); defer { lock.unlock() }; count += 1; main = main || Thread.isMainThread }
    var snapshot: (count: Int, main: Bool) { lock.lock(); defer { lock.unlock() }; return (count, main) }
}

@MainActor private final class DelayedActivationSession: PlaybackAudioSession {
    var hold = false
    var waiting = false
    var failure: Error?
    private var continuation: CheckedContinuation<Void, Never>?
    func activate() async throws {
        let failure = self.failure
        if hold { waiting = true; await withCheckedContinuation { continuation = $0 } }
        if let failure { throw failure }
    }
    func release() { continuation?.resume(); continuation = nil; hold = false }
    func deactivate() async throws {}
}

@MainActor private final class RecordingBackgroundTasks: PlaybackBackgroundTasks {
    var preparation: UIBackgroundTaskIdentifier?
    var expirations: [UIBackgroundTaskIdentifier: @MainActor @Sendable () -> Void] = [:]
    var ended: [UIBackgroundTaskIdentifier] = []
    var onPreparation: (() -> Void)?
    func begin(_ name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        let identifier = UIBackgroundTaskIdentifier(rawValue: expirations.count + 1)
        expirations[identifier] = expiration
        if name == "Prepare current song" { preparation = identifier; onPreparation?() }
        return identifier
    }
    func end(_ identifier: UIBackgroundTaskIdentifier) { ended.append(identifier) }
}

@MainActor private final class DelayedDeactivationSession: PlaybackAudioSession {
    var hold = false
    var waiting = false
    var activations = 0
    private var continuation: CheckedContinuation<Void, Never>?
    func activate() async throws { activations += 1 }
    func deactivate() async throws {
        if hold { waiting = true; await withCheckedContinuation { continuation = $0 } }
    }
    func release() { hold = false; continuation?.resume(); continuation = nil }
}

private actor CacheDownloadProbe {
    private(set) var calls = 0
    func download(_ url: URL) async throws -> (URL, URLResponse) {
        calls += 1
        try await Task.sleep(for: .milliseconds(200))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: file)
        return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Real streaming-fixture media has its own lifetime. Cache retirement must not
/// delete the source backing an intentionally uncached AVPlayer URL request.
private final class FixtureStreamingMediaFiles {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var files: [Int: URL] = [:]
    func add(_ id: Int, bytes: Data) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(String(id) + ".wav")
        try bytes.write(to: file)
        files[id] = file
    }
    func file(for id: Int) -> URL? { files[id] }
    deinit { try? FileManager.default.removeItem(at: root) }
}

private actor PriorityDeferralAPITransport: HTTPTransport {
    private let fallback = UITestTransport()
    private(set) var probes = 0
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/capabilities") == true || request.url?.path.hasSuffix("/server-proof") == true { probes += 1 }
        return try await fallback.send(request)
    }
}

actor StartupCacheProbe {
    private var held = false
    private var ignoringCancellation = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    private(set) var cancellations = 0
    private(set) var calls = 0
    private(set) var requestedIDs: [Int] = []
    func holdDownloads(ignoringCancellation: Bool = false) { held = true; self.ignoringCancellation = ignoringCancellation }
    func releaseDownloads() { held = false; let previous = releaseWaiter; releaseWaiter = nil; previous?.resume() }
    func download(_ url: URL, bytes: Data) async throws -> (URL, URLResponse) {
        calls += 1
        if let id = Int(url.lastPathComponent) { requestedIDs.append(id) }
        if held {
            waiting = true
            if ignoringCancellation {
                await withCheckedContinuation { releaseWaiter = $0 }
            } else {
                do { while held { try await Task.sleep(for: .milliseconds(10)) } }
                catch { cancellations += 1; waiting = false; throw error }
            }
            waiting = false
        }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try bytes.write(to: target)
        return (target, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private actor PreparationDeadlineGate {
    private var held = true
    func wait() async throws {
        while held { try await Task.sleep(for: .milliseconds(10)) }
    }
    func expire() { held = false }
}
