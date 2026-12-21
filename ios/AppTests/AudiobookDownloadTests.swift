import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

final class AudiobookDownloadTests: XCTestCase {
    @MainActor func testRealBookTransferStopsReceivingDuringPriorityAndSameTaskCompletesIdenticalBytes() async throws {
        let server = try RangeDownloadFixture()
        defer { server.stop() }
        for _ in 0..<200 where server.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port)
        let local = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/fixture"))
        let api = APIClient(transport: AdvisoryBookTransport(singlePartByteCount: server.payloadSize), store: UITestStore())
        try await api.login(endpoint: "https://book-download.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        var created: [URLSessionDownloadTask] = []
        let downloads = AudiobookDownloads(api: api, configuration: { _ in .ephemeral }, makeDownloadTask: { session, _, resume in
            // Only the injectable fixture transport rewrites the validated URL.
            XCTAssertNil(resume)
            let task = session.downloadTask(with: local); created.append(task); return task
        })
        defer { downloads.clear() }
        await downloads.download("book-one")
        let task = try XCTUnwrap(created.first)
        for _ in 0..<300 where task.countOfBytesReceived < 128 * 1024 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(task.countOfBytesReceived, 128 * 1024)
        let priority = UUID(); downloads.setExplicitPlaybackPriority(priority, enabled: true)
        XCTAssertEqual(task.state, .suspended)
        // Let an already-delivered delegate update drain before comparing bytes.
        try await Task.sleep(for: .milliseconds(150))
        let paused = task.countOfBytesReceived
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(task.countOfBytesReceived, paused, "A suspended system task must yield transfer work to immediate playback")
        XCTAssertFalse(downloads.complete("book-one"))
        downloads.setExplicitPlaybackPriority(priority, enabled: false)
        for _ in 0..<600 where !downloads.complete("book-one") && downloads.errors["book-one"] == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(downloads.complete("book-one"), downloads.errors["book-one"] ?? "Transfer failed to resume")
        XCTAssertEqual(created.count, 1, "The app must retain one system download task across priority")
        let book = try XCTUnwrap(downloads.records["book-one"]?.book), part = try XCTUnwrap(book.parts?.first)
        let file = try XCTUnwrap(downloads.file(book, part: part))
        XCTAssertEqual(try Data(contentsOf: file), server.expectedPayload)
    }

    @MainActor func testExplicitPrioritySuspendsSameTaskOnceAndOnlyFinalTokenResumesIt() async throws {
        let (api, unused, _, probe) = try await makeAdvisoryDownloads(hold: true)
        unused.clear()
        var scheduling: [(URLSessionDownloadTask, AudiobookDownloads.TransferAction)] = []
        let downloads = AudiobookDownloads(api: api, configuration: Self.advisoryConfiguration(probe), taskScheduling: { task, action in
            scheduling.append((task, action))
            switch action { case .suspend: task.suspend(); case .resume: task.resume() }
        })
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        await downloads.download("book-one")
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let original = try XCTUnwrap(scheduling.first?.0), progress = downloads.fraction("book-one")
        let first = UUID(), replacement = UUID()
        downloads.setExplicitPlaybackPriority(first, enabled: true)
        downloads.setExplicitPlaybackPriority(first, enabled: true)
        downloads.setExplicitPlaybackPriority(replacement, enabled: true)
        XCTAssertEqual(scheduling.map(\.1), [.resume, .suspend])
        XCTAssertEqual(original.state, .suspended)
        downloads.setExplicitPlaybackPriority(first, enabled: false)
        XCTAssertEqual(scheduling.count, 2, "An older end cannot open replacement priority")
        downloads.setExplicitPlaybackPriority(replacement, enabled: false)
        XCTAssertEqual(scheduling.map(\.1), [.resume, .suspend, .resume])
        XCTAssertTrue(scheduling.allSatisfy { $0.0 === original }, "Priority resumes the existing system task, not a replacement download")
        XCTAssertGreaterThanOrEqual(downloads.fraction("book-one"), progress)
        XCTAssertEqual(downloads.records["book-one"]?.userPaused, false)
    }

    @MainActor func testRemovalIntentPreventsPriorityReleaseWhileTaskEnumerationIsHeld() async throws {
        let (api, unused, _, probe) = try await makeAdvisoryDownloads(hold: true)
        unused.clear()
        let enumeration = HeldDownloadTaskEnumeration()
        var scheduling: [AudiobookDownloads.TransferAction] = []
        let downloads = AudiobookDownloads(api: api, configuration: Self.advisoryConfiguration(probe), taskScheduling: { task, event in
            scheduling.append(event)
            switch event { case .suspend: task.suspend(); case .resume: task.resume() }
        }, enumerateTasks: { await enumeration.tasks($0) })
        defer { enumeration.release(); downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        await downloads.download("book-one")
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let priority = UUID(); downloads.setExplicitPlaybackPriority(priority, enabled: true)
        enumeration.hold = true
        let removal = Task { await downloads.remove("book-one") }
        for _ in 0..<200 where !enumeration.waiting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(enumeration.waiting)
        downloads.setExplicitPlaybackPriority(priority, enabled: false)
        XCTAssertEqual(scheduling, [.resume, .suspend], "Removal intent must fence resumption before allTasks returns")
        XCTAssertEqual(downloads.records["book-one"]?.userPaused, true)
        enumeration.release(); _ = await removal.value
        XCTAssertNil(downloads.records["book-one"])
        XCTAssertFalse(downloads.working.contains("book-one"))
        XCTAssertEqual(scheduling, [.resume, .suspend])
    }

    @MainActor func testEditionReplacementRequiresItsOwnCompletedRemovalAndCannotOverrideUserRemovalOrAccountClear() async throws {
        for interruption in ["none", "remove", "account"] {
            let (api, unused, transport, probe) = try await makeAdvisoryDownloads(hold: true)
            unused.clear()
            let enumeration = HeldDownloadTaskEnumeration()
            var created: [URLSessionDownloadTask] = []
            let downloads = AudiobookDownloads(api: api, configuration: Self.advisoryConfiguration(probe),
                makeDownloadTask: { session, url, resume in
                    let task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
                    created.append(task); return task
                }, enumerateTasks: { await enumeration.tasks($0) })
            defer { enumeration.release(); downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
            await downloads.download("book-one")
            for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(created.count, 1)
            await transport.replaceEdition()
            enumeration.hold = true
            let replacement = Task { await downloads.download("book-one") }
            for _ in 0..<200 where enumeration.waitingCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(enumeration.waitingCount, 1, "Hold the replacement's internal old-edition removal")
            var userRemoval: Task<UUID?, Never>?
            if interruption == "remove" {
                userRemoval = Task { await downloads.remove("book-one") }
                for _ in 0..<200 where enumeration.waitingCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(enumeration.waitingCount, 2)
            } else if interruption == "account" { downloads.clear() }
            enumeration.release()
            await replacement.value
            _ = await userRemoval?.value
            if interruption == "none" {
                XCTAssertEqual(downloads.records["book-one"]?.manifest.book.sourceRevision, "replacement")
                XCTAssertEqual(created.count, 2, "A successful matching internal removal must permit the new edition")
            } else {
                XCTAssertNil(downloads.records["book-one"], interruption)
                XCTAssertFalse(downloads.working.contains("book-one"), interruption)
                XCTAssertNil(downloads.errors["book-one"], interruption)
                XCTAssertEqual(created.count, 1, "A retired replacement must not schedule its captured manifest")
            }
        }
    }

    @MainActor func testStaleGrantFailureCannotRecreateErrorAfterUserRemoval() async throws {
        let (api, downloads, transport, probe) = try await makeAdvisoryDownloads(hold: true)
        _ = api
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        await downloads.download("book-one")
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await transport.holdNextGrantFailure()
        let stale = Task { await downloads.download("book-one") }
        for _ in 0..<200 { if await transport.grantFailureWaiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await transport.grantFailureWaiting; XCTAssertTrue(waiting)
        await downloads.remove("book-one")
        await transport.releaseGrantFailure()
        await stale.value
        XCTAssertNil(downloads.records["book-one"])
        XCTAssertNil(downloads.errors["book-one"], "The removed request cannot publish a ghost download error")
        XCTAssertFalse(downloads.working.contains("book-one"))
    }

    @MainActor func testPriorityEndCannotResumeUserPausedRemovedOrOldAccountTasks() async throws {
        for action in ["pause", "remove", "account"] {
            let (api, unused, _, probe) = try await makeAdvisoryDownloads(hold: true)
            unused.clear()
            var scheduling: [AudiobookDownloads.TransferAction] = []
            let downloads = AudiobookDownloads(api: api, configuration: Self.advisoryConfiguration(probe), taskScheduling: { task, event in
                scheduling.append(event)
                switch event { case .suspend: task.suspend(); case .resume: task.resume() }
            })
            defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
            await downloads.download("book-one")
            for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
            let priority = UUID(); downloads.setExplicitPlaybackPriority(priority, enabled: true)
            if action == "pause" { await downloads.pause("book-one") }
            else if action == "remove" { await downloads.remove("book-one") }
            else { downloads.clear(); await api.logout(); await downloads.configure() }
            downloads.setExplicitPlaybackPriority(priority, enabled: false)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(scheduling, [.resume, .suspend], action)
            XCTAssertFalse(downloads.working.contains("book-one"), action)
        }
    }

    @MainActor func testPriorityDefersNewPartsAndPolicyStillFencesSuspendedTaskResume() async throws {
        let (api, unused, _, probe) = try await makeAdvisoryDownloads(hold: true)
        unused.clear()
        var scheduling: [AudiobookDownloads.TransferAction] = []
        let downloads = AudiobookDownloads(api: api, configuration: Self.advisoryConfiguration(probe), taskScheduling: { task, event in
            scheduling.append(event)
            switch event { case .suspend: task.suspend(); case .resume: task.resume() }
        })
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        let initial = UUID(); downloads.setExplicitPlaybackPriority(initial, enabled: true)
        await downloads.download("book-one")
        XCTAssertTrue(scheduling.isEmpty); XCTAssertTrue(probe.requests.isEmpty)
        downloads.setExplicitPlaybackPriority(initial, enabled: false)
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let second = UUID(); downloads.setExplicitPlaybackPriority(second, enabled: true)
        downloads.updatePlaybackPriority(book: nil, position: 0, rate: 1,
            plan: PredictiveCachePlan(mode: .degraded, deferNonessential: true))
        downloads.setExplicitPlaybackPriority(second, enabled: false)
        XCTAssertEqual(scheduling, [.resume, .suspend], "Ending explicit priority cannot bypass the active network policy")
        downloads.updatePlaybackPriority(book: nil, position: 0, rate: 1, plan: PredictiveCachePlan())
        XCTAssertEqual(scheduling, [.resume, .suspend, .resume])
    }

    @MainActor func testPredictionDoesNotCreateAnUnrequestedBookDownload() async throws {
        let (api, downloads, transport, probe) = try await makeAdvisoryDownloads()
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        let book = try await api.audiobook("book-one")
        downloads.updatePlaybackPriority(book:book,position:150,rate:2,
            plan:PredictiveCachePlan(mode:.preparing,targetSeconds:1800,deferNonessential:true))
        await Task.yield()
        XCTAssertTrue(downloads.records.isEmpty); XCTAssertTrue(probe.requests.isEmpty)
        let count = await transport.downloadRequests
        XCTAssertEqual(count,0); XCTAssertEqual(downloads.playbackCoverageSeconds,0)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(downloads.complete("book-one"))
        XCTAssertEqual(probe.requests,[1,2,0],"A later explicit request retains the advisory current-part priority")
    }

    @MainActor func testPredictionPrioritizesCurrentPartOfAnExistingRequestedBook() async throws {
        let (_, downloads, _, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        let plan = PredictiveCachePlan(mode:.preparing,targetSeconds:900,deferNonessential:true)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:plan)
        await downloads.download("book-one"); await downloads.download("book-two")
        XCTAssertTrue(probe.requests.isEmpty); XCTAssertTrue(downloads.working.isEmpty)
        let book = try XCTUnwrap(downloads.records["book-two"]?.book)
        downloads.updatePlaybackPriority(book:book,position:150,rate:2,plan:plan)
        for _ in 0..<200 where probe.requests.isEmpty { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests,[1],"A requested book should fetch the current missing part before earlier chapters")
        XCTAssertEqual(downloads.working,["book-two"])
        XCTAssertEqual(downloads.records["book-one"]?.networkDeferred,true)
        XCTAssertEqual(downloads.playbackCoverageSeconds,0,"A partial part is not verified offline coverage")
    }

    @MainActor func testPolicyClearDrainsOneDeferredBookAndPreservesUserPauseAcrossRestore() async throws {
        let (api, downloads, _, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,
            plan:PredictiveCachePlan(mode:.degraded,deferNonessential:true))
        await downloads.download("book-one"); await downloads.download("book-two")
        await downloads.pause("book-one")
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:PredictiveCachePlan())
        for _ in 0..<200 where probe.requests.isEmpty { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(downloads.working,["book-two"]); XCTAssertEqual(probe.requests,[0])
        XCTAssertEqual(downloads.records["book-one"]?.userPaused,true)
        let restored = AudiobookDownloads(api:api,configuration:Self.advisoryConfiguration(probe))
        defer { restored.clear() }
        await restored.configure()
        XCTAssertEqual(restored.records["book-one"]?.userPaused,true)
        restored.updatePlaybackPriority(book:restored.records["book-one"]?.book,position:0,rate:1,plan:PredictiveCachePlan())
        await Task.yield()
        XCTAssertFalse(restored.working.contains("book-one")); XCTAssertEqual(probe.requests,[0])
    }

    @MainActor func testPolicyRecoveryDoesNotStartEveryDeferredDownloadAtOnce() async throws {
        let (_, downloads, _, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,
            plan:PredictiveCachePlan(mode:.degraded,deferNonessential:true))
        await downloads.download("book-one"); await downloads.download("book-two")
        for _ in 0..<10 { downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:PredictiveCachePlan()) }
        for _ in 0..<200 where probe.requests.isEmpty { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests.count,1); XCTAssertEqual(downloads.working.count,1)
        XCTAssertEqual(downloads.records.values.filter { $0.networkDeferred == true }.count,1)
    }

    @MainActor func testPredictionDoesNotCancelAnInFlightPartOrResetPartialProgress() async throws {
        let (_, downloads, _, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        await downloads.download("book-one")
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for:.milliseconds(10)) }
        let before = downloads.fraction("book-one")
        XCTAssertGreaterThan(before,0)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,
            plan:PredictiveCachePlan(mode:.degraded,deferNonessential:true))
        await Task.yield()
        XCTAssertEqual(downloads.fraction("book-one"),before)
        XCTAssertEqual(probe.requests,[0]); XCTAssertEqual(probe.stopped,0)
        XCTAssertTrue(downloads.working.contains("book-one"))
    }

    @MainActor func testOrdinaryCellularMusicRestrictionStillAllowsExplicitBookDownloadAndResume() async throws {
        let (_, downloads, transport, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        var policy = NetworkResiliencePolicy()
        let plan = policy.plan(options:NetworkResilienceOptions(),path:ResiliencePath(.cellular,expensive:true),
            lowPower:false,lowBattery:false,now:Date())
        XCTAssertEqual(plan.mode,.restricted); XCTAssertFalse(plan.allowDownloads)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:plan)
        await downloads.download("book-one")
        for _ in 0..<200 where downloads.fraction("book-one") == 0 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests,[0]); XCTAssertTrue(downloads.working.contains("book-one"))
        XCTAssertFalse(downloads.isDeferred("book-one"))
        await downloads.pause("book-one")
        for _ in 0..<200 where downloads.errors["book-one"] == nil { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(downloads.records["book-one"]?.userPaused,true)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:plan)
        await Task.yield()
        XCTAssertFalse(downloads.working.contains("book-one"),"A policy refresh must retain the user's Pause")
        await downloads.download("book-one")
        for _ in 0..<200 where probe.requests.count < 2 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests,[0,0]); XCTAssertTrue(downloads.working.contains("book-one"))
        XCTAssertFalse(downloads.isDeferred("book-one"))
        let manifests = await transport.downloadRequests
        XCTAssertEqual(manifests,2)
    }

    @MainActor func testExplicitDownloadAndResumeExposePredictionDeferralWithoutRepeatedManifestReads() async throws {
        let (_, downloads, transport, probe) = try await makeAdvisoryDownloads(hold:true)
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        var policy = NetworkResiliencePolicy()
        let now = Date()
        policy.replacePredictions([NetworkPrediction(start:now.addingTimeInterval(60),duration:180,
            impact:.high,confidence:.high)],at:now)
        let plan = policy.plan(options:NetworkResilienceOptions(),path:ResiliencePath(.wifi),
            lowPower:false,lowBattery:false,now:now)
        XCTAssertEqual(plan.mode,.preparing)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:plan)
        await downloads.download("book-one")
        XCTAssertTrue(downloads.isDeferred("book-one")); XCTAssertNil(downloads.errors["book-one"])
        for _ in 0..<3 { await downloads.download("book-one") }
        let initialManifests = await transport.downloadRequests
        XCTAssertEqual(initialManifests,1); XCTAssertTrue(probe.requests.isEmpty)
        await downloads.pause("book-one")
        XCTAssertFalse(downloads.isDeferred("book-one")); XCTAssertEqual(downloads.records["book-one"]?.userPaused,true)
        await downloads.download("book-one")
        XCTAssertTrue(downloads.isDeferred("book-one")); XCTAssertEqual(downloads.records["book-one"]?.userPaused,false)
        XCTAssertTrue(probe.requests.isEmpty)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:PredictiveCachePlan())
        for _ in 0..<200 where probe.requests.isEmpty { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests,[0]); XCTAssertFalse(downloads.isDeferred("book-one"))
        XCTAssertTrue(downloads.working.contains("book-one"))
        let resumedManifests = await transport.downloadRequests
        XCTAssertEqual(resumedManifests,2,"Prediction withdrawal resumes saved requested work without another grant read")
    }

    @MainActor func testMusicHandoffClearsBookDownloadPriorityWithoutAPolicyChange() async throws {
        let (api, downloads, _, probe) = try await makeAdvisoryDownloads(hold:true)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads)
        defer { books.clear(); music.stop(); AdvisoryBookProtocol.registry.remove(probe.key) }
        let book = try await api.audiobook("book-one")
        let plan = PredictiveCachePlan(mode:.preparing,targetSeconds:900,deferNonessential:true)
        // Install the same priority that book publication supplies, then cross
        // the real store handoff boundary while a requested part is in flight.
        downloads.updatePlaybackPriority(book:book,position:150,rate:1,plan:plan)
        await downloads.download(book.id)
        for _ in 0..<200 where downloads.fraction(book.id) == 0 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(probe.requests,[1]); XCTAssertTrue(downloads.working.contains(book.id))
        books.stopForMusic()
        XCTAssertEqual(probe.stopped,0,"A handoff must leave the in-flight part intact")
        probe.finishHeldTransfers()
        for _ in 0..<200 where !downloads.isDeferred(book.id) { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(downloads.completedParts(book.id),1)
        XCTAssertTrue(downloads.isDeferred(book.id)); XCTAssertTrue(downloads.working.isEmpty)
        XCTAssertEqual(probe.requests,[1],"The departed book must not keep starting parts under unchanged advice")
        XCTAssertEqual(downloads.playbackCoverageSeconds,0)
        XCTAssertEqual(downloads.records[book.id]?.userPaused,false,"Deferral is separate from a user Pause")
    }

    @MainActor func testBookCoverageUsesRateAndCompleteContiguousPartsAndMusicOffKeepsBooks() async throws {
        let (_, downloads, _, probe) = try await makeAdvisoryDownloads()
        defer { downloads.clear(); AdvisoryBookProtocol.registry.remove(probe.key) }
        let off = PredictiveCachePlan(mode:.off,byteLimit:0,windowCount:0,allowDownloads:false)
        downloads.updatePlaybackPriority(book:nil,position:0,rate:1,plan:off)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(downloads.complete("book-one"),"Music cache Off must not disable requested permanent books")
        let book = try XCTUnwrap(downloads.records["book-one"]?.book)
        downloads.updatePlaybackPriority(book:book,position:150,rate:2,plan:off)
        XCTAssertEqual(downloads.playbackCoverageSeconds,105,accuracy:0.001)
        let parts = try XCTUnwrap(book.parts)
        let last = try XCTUnwrap(downloads.file(book,part:parts[2]))
        let resume = last.appendingPathExtension("resume")
        try Data("opaque-saved-resume-fixture".utf8).write(to:resume)
        try FileManager.default.removeItem(at:last)
        XCTAssertEqual(downloads.playbackCoverageSeconds,45,accuracy:0.001)
        downloads.updatePlaybackPriority(book:book,position:150,rate:1,plan:PredictiveCachePlan())
        XCTAssertEqual(downloads.playbackCoverageSeconds,90,accuracy:0.001)
        XCTAssertTrue(FileManager.default.fileExists(atPath:resume.path),"Advisory changes must not discard resume data")
        let current = try XCTUnwrap(downloads.file(book,part:parts[1]))
        try Data([0]).write(to:current)
        XCTAssertEqual(downloads.playbackCoverageSeconds,0,"A truncated current part must end playable coverage")
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(book)) as? [String:Any])
        object["audioRevision"] = "different-edition"
        let changed = try JSONDecoder().decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:object))
        downloads.updatePlaybackPriority(book:changed,position:0,rate:1,plan:off)
        XCTAssertEqual(downloads.playbackCoverageSeconds,0,"Never advertise saved parts of another edition")
        downloads.updatePlaybackPriority(book:book,position:150,rate:.nan,plan:off)
        XCTAssertEqual(downloads.playbackCoverageSeconds,0)
    }

    @MainActor private func makeAdvisoryDownloads(hold: Bool = false) async throws -> (APIClient,AudiobookDownloads,AdvisoryBookTransport,AdvisoryBookProbe) {
        let transport = AdvisoryBookTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let probe = AdvisoryBookProbe(hold:hold); AdvisoryBookProtocol.registry.add(probe)
        return (api,AudiobookDownloads(api:api,configuration:Self.advisoryConfiguration(probe)),transport,probe)
    }
    private static func advisoryConfiguration(_ probe: AdvisoryBookProbe) -> @MainActor (String) -> URLSessionConfiguration {
        { _ in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AdvisoryBookProtocol.self]
            config.httpAdditionalHeaders = ["X-Advisory-Fixture":probe.key]
            return config
        }
    }

    @MainActor func testPausingPartialDownloadKeepsItsProgressAndCanResume() async throws {
        let api = APIClient(transport:DownloadContractTransport(fail:false,holdTransfer:true),store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        defer { downloads.clear() }
        await downloads.download("book-one")
        for _ in 0..<300 where downloads.fraction("book-one") < 0.5 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(downloads.fraction("book-one"),0.5,accuracy:0.01)
        XCTAssertTrue(downloads.working.contains("book-one")); XCTAssertFalse(downloads.complete("book-one"))
        await downloads.pause("book-one")
        for _ in 0..<300 where downloads.errors["book-one"] == nil { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(downloads.working.contains("book-one"))
        XCTAssertEqual(downloads.fraction("book-one"),0.5,accuracy:0.01,"Pausing must retain the displayed partial progress")
        await downloads.download("book-one")
        XCTAssertTrue(downloads.working.contains("book-one")); XCTAssertFalse(downloads.complete("book-one"))
    }
    @MainActor func testCompleteBookSurvivesStoreRecreationAndExplicitErasure() async throws {
        let api = try await makeAPI()
        let first = AudiobookDownloads(api:api, configuration:Self.configuration)
        await first.download("book-one")
        for _ in 0..<300 where !first.complete("book-one") && first.errors["book-one"] == nil { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(first.complete("book-one"), first.errors["book-one"] ?? "Download did not finish")
        let record = try XCTUnwrap(first.records["book-one"])
        let part = try XCTUnwrap(record.manifest.book.parts?.first)
        let file = try XCTUnwrap(first.file(record.manifest.book, part:part))
        let playable = try await AVURLAsset(url:file).load(.isPlayable)
        XCTAssertTrue(playable, "Completed files must be usable by native offline playback")
        first.checkpoint("book-one", position:0.75, remoteStamp:123)
        let restored = AudiobookDownloads(api:api, configuration:Self.configuration)
        await restored.configure()
        XCTAssertTrue(restored.complete("book-one"))
        XCTAssertEqual(restored.records["book-one"]?.lastPosition, 0.75)
        XCTAssertEqual(restored.records["book-one"]?.remoteStamp, 123)
        await restored.remove("book-one")
        XCTAssertFalse(restored.complete("book-one")); XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
        restored.clear(); first.clear(); await api.logout()
    }
    @MainActor func testFailedHTTPTransferNeverBecomesAnOfflineBook() async throws {
        let api = try await makeAPI(fail:true)
        let downloads = AudiobookDownloads(api:api, configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where downloads.working.contains("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(downloads.complete("book-one")); XCTAssertNotNil(downloads.errors["book-one"])
        downloads.clear(); XCTAssertTrue(downloads.records.isEmpty); await api.logout()
    }
    @MainActor func testEmptySuccessfulResponseNeverBecomesAnOfflineBook() async throws {
        let api = try await makeAPI(empty:true)
        let downloads = AudiobookDownloads(api:api, configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where downloads.working.contains("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(downloads.complete("book-one")); XCTAssertNotNil(downloads.errors["book-one"])
        downloads.clear(); await api.logout()
    }
    @MainActor func testCompletedDownloadStartsWhileProgressAndOwnershipRequestsAreBlocked() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport, store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        let downloads = AudiobookDownloads(api:api, configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(downloads.complete("book-one"))
        let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
        let audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api, music:music, audioSession:audio, downloads:downloads)
        await books.restore()
        let book = try XCTUnwrap(downloads.records["book-one"]?.manifest.book)
        await transport.blockProgress()
        books.play(book)
        // The fake transport stays blocked until releaseProgress below. Allow
        // the normal simulator media-readiness window without imposing a hardware
        // performance assertion: a network dependency would remain blocked forever.
        for _ in 0..<500 where audio.activations == 0 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(audio.activations,0,"Local playback must not wait for server reads; preparing=\(books.preparing), offline=\(books.offline), message=\(books.message ?? "none")")
        XCTAssertNil(books.message)
        books.clear(); await transport.releaseProgress(); music.stop(); await api.logout()
    }
    @MainActor func testDownloadedStartupStallRecoversLocalProgressWithoutAnotherServerSession() async throws {
        let transport = DownloadContractTransport(fail:false,longAudio:true)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let record = try XCTUnwrap(downloads.records["book-one"])
        let file = try XCTUnwrap(downloads.file(record.book,part:try XCTUnwrap(record.book.parts?.first)))
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let stalled = StalledBookPlayer()
        let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads,player:stalled)
        defer { books.clear(); music.stop() }
        await books.restore(); books.play(record.book,startingAt:20)
        for _ in 0..<500 where books.preparing || books.manifest == nil { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertNotNil(books.manifest,"A local player must retain its audio while acquiring the online lease")
        XCTAssertFalse(books.offline)
        XCTAssertEqual(books.position,20,accuracy:0.01)
        XCTAssertTrue(books.showsPauseControl)
        let lease = books.manifest?.lease
        let beginCount = await transport.beginRequests
        let stateCount = await transport.stateRequests
        // The already-requested local audio must recover even if Wi-Fi drops
        // after the ownership handshake. The first player never advances.
        await transport.setOffline(true)
        books.checkPlaybackProgress(now:Date().addingTimeInterval(9))
        for _ in 0..<500 where books.position < 20.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,20.25,"Recovery must restore observed AVPlayer progress, not just a Playing flag")
        XCTAssertTrue(books.playing,books.message ?? "Local recovery did not resume")
        XCTAssertEqual(books.manifest?.lease,lease)
        XCTAssertEqual(books.book?.id,record.book.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        XCTAssertEqual(downloads.records[record.book.id]?.transferId,record.transferId)
        let finalBegins = await transport.beginRequests, finalStates = await transport.stateRequests
        XCTAssertEqual(finalBegins,beginCount,"A decoder stall must not create another playback session")
        XCTAssertEqual(finalStates,stateCount,"Local stall recovery must not wait for a network ownership read")
        books.pause()
        XCTAssertEqual(try XCTUnwrap(downloads.records[record.book.id]?.lastPosition),books.position,accuracy:0.01)
        XCTAssertGreaterThan(books.position,20.25,"The recovered place must remain durable")
    }
    @MainActor func testLocalPauseRecoversWhileProgressSynchronizationNeverReturns() async throws {
        let transport = DownloadContractTransport(fail:false,longAudio:true)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let record = try XCTUnwrap(downloads.records["book-one"])
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession()), player = AVPlayer()
        let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads,player:player)
        defer { books.clear(); music.stop() }
        await books.restore(); await transport.blockProgress()
        books.play(record.book,startingAt:20)
        for _ in 0..<500 where books.position < 21.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,21.25)
        // Let the ten-second maintenance pass join the held progress request.
        // A watchdog in that same task can no longer inspect the local engine.
        try await Task.sleep(for:.seconds(11))
        let blocked = await transport.progressReadWaiting
        XCTAssertTrue(blocked)
        player.pause() // Simulate the ready/no-error pause seen in the phone log.
        let stopped = player.currentTime().seconds
        XCTAssertEqual(player.currentItem?.status,.readyToPlay); XCTAssertNil(player.currentItem?.error)
        for _ in 0..<250 where books.position < stopped+1.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,stopped+1.25,"Local recovery must run while server progress synchronization never returns")
        XCTAssertTrue(books.playing,books.message ?? "Local playback remained paused")
        XCTAssertTrue(downloads.complete(record.book.id))
        XCTAssertEqual(downloads.records[record.book.id]?.transferId,record.transferId)
        let stillBlocked = await transport.progressReadWaiting, begins = await transport.beginRequests
        XCTAssertTrue(stillBlocked); XCTAssertEqual(begins,0,"A local repair must not wait for another server session")
        await transport.releaseProgress()
        books.pause()
    }
    @MainActor func testWallClockRecoveryHonorsPauseAndMusicHandoff() async throws {
        for switchToMusic in [false,true] {
            let transport = DownloadContractTransport(fail:false,longAudio:true)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
            await downloads.download("book-one")
            for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
            let book = try XCTUnwrap(downloads.records["book-one"]?.book)
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession()), player = AVPlayer()
            let audio = DownloadPlaybackAudio()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads,player:player)
            defer { books.clear(); music.stop() }
            await books.restore(); await transport.setOffline(true)
            books.play(book,startingAt:20)
            for _ in 0..<500 where books.position < 21.25 { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertGreaterThan(books.position,21.25)
            player.pause()
            if switchToMusic { books.stopForMusic() } else { books.pause() }
            let stopped = books.position, activations = audio.activations
            try await Task.sleep(for:.seconds(3))
            XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing); XCTAssertFalse(books.showsPauseControl)
            XCTAssertEqual(books.position,stopped,accuracy:0.01)
            XCTAssertEqual(audio.activations,activations,"A requested Pause or music handoff must cancel local recovery")
            XCTAssertTrue(downloads.complete(book.id))
        }
    }
    @MainActor func testDownloadedResumeAdvancesWhileOwnershipReadNeverReturns() async throws {
        for rebuilding in [false,true] {
            let transport = DownloadContractTransport(fail:false,longAudio:true)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
            await downloads.download("book-one")
            for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
            let record = try XCTUnwrap(downloads.records["book-one"])
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            let player: AVPlayer = rebuilding ? StalledBookPlayer() : AVPlayer()
            let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads,player:player)
            defer { books.clear(); music.stop() }
            await books.restore(); books.play(record.book,startingAt:20)
            for _ in 0..<500 where books.preparing || books.manifest == nil { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertNotNil(books.manifest)
            if rebuilding { books.checkPlaybackProgress(now:Date().addingTimeInterval(9)) }
            for _ in 0..<500 where books.position < 20.25 { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertGreaterThan(books.position,20.25)
            books.pause(); let paused = books.position, lease = books.manifest?.lease
            let begins = await transport.beginRequests
            await transport.holdStateRead()
            books.resume()
            for _ in 0..<500 where books.position < paused+0.25 { try await Task.sleep(for:.milliseconds(20)) }
            let blocked = await transport.stateReadWaiting
            XCTAssertTrue(blocked,"Keep the server response suspended even when cancellation is requested")
            XCTAssertGreaterThan(books.position,paused+0.25,"A completed download must resume without waiting for server ownership; rebuilding=\(rebuilding)")
            XCTAssertTrue(books.playing,books.message ?? "Downloaded playback did not resume")
            XCTAssertFalse(books.preparing)
            XCTAssertEqual(books.manifest?.lease,lease)
            XCTAssertTrue(downloads.complete(record.book.id))
            let finalBegins = await transport.beginRequests
            XCTAssertEqual(finalBegins,begins,"Resuming local audio must retain the accepted session")
            // Release after the assertions: a network dependency cannot pass this test.
            await transport.releaseStateRead()
            books.pause()
        }
    }
    @MainActor func testPauseOrMusicSelectionCancelsDownloadedResumeWaitingForOwnership() async throws {
        for switchToMusic in [false,true] {
            let transport = DownloadContractTransport(fail:false,longAudio:true)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
            await downloads.download("book-one")
            for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
            let record = try XCTUnwrap(downloads.records["book-one"])
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            let audio = DownloadPlaybackAudio()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
            await books.restore(); books.play(record.book,startingAt:20)
            for _ in 0..<500 where books.manifest == nil || books.position < 20.25 { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertNotNil(books.manifest)
            books.pause(); await transport.holdStateRead(); books.resume()
            for _ in 0..<100 { if await transport.stateReadWaiting { break }; try await Task.sleep(for:.milliseconds(10)) }
            let waiting = await transport.stateReadWaiting; XCTAssertTrue(waiting)
            if switchToMusic { books.stopForMusic() } else { books.pause() }
            let paused = books.position, activations = audio.activations
            // Wait beyond the local-read deadline, then deliver the old response.
            try await Task.sleep(for:.milliseconds(1200))
            await transport.releaseStateRead()
            try await Task.sleep(for:.milliseconds(150))
            XCTAssertFalse(books.showsPauseControl); XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
            XCTAssertEqual(books.position,paused,accuracy:0.01)
            XCTAssertEqual(audio.activations,activations,"A cancelled resume must not reactivate audio")
            XCTAssertTrue(downloads.complete(record.book.id))
            books.clear(); music.stop()
        }
    }
    @MainActor func testScopedRemoteResumeCannotTakeOwnershipOrFallBackOfflineAfterItsFinalRead() async throws {
        for loseNetwork in [false,true] {
            let transport = DownloadContractTransport(fail:false,longAudio:true)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
            await downloads.download("book-one")
            for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
            let record = try XCTUnwrap(downloads.records["book-one"])
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            let audio = DownloadPlaybackAudio()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
            defer { books.clear(); music.stop(); downloads.clear() }
            await books.restore(); books.play(record.book,startingAt:20)
            for _ in 0..<500 where books.manifest == nil || books.offline || books.position < 20.25 {
                try await Task.sleep(for:.milliseconds(20))
            }
            let lease = try XCTUnwrap(books.manifest?.lease)
            XCTAssertFalse(books.offline)
            books.pause()
            let paused = books.position, activations = audio.activations
            let begins = await transport.beginRequests
            // The owner adapter already checked this lease. Change authority while
            // the existing resume method performs its independent final read.
            await transport.holdStateRead()
            XCTAssertTrue(books.remote("resume",position:nil,expectedLease:lease))
            for _ in 0..<100 { if await transport.stateReadWaiting { break }; try await Task.sleep(for:.milliseconds(10)) }
            let waiting = await transport.stateReadWaiting; XCTAssertTrue(waiting)
            if loseNetwork { await transport.setOffline(true) }
            else { await transport.replaceStateLease() }
            await transport.releaseStateRead()
            for _ in 0..<300 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertFalse(books.showsPauseControl); XCTAssertFalse(books.playing)
            XCTAssertEqual(books.position,paused,accuracy:0.01)
            XCTAssertEqual(audio.activations,activations,"A remote resume must not activate after authority cannot be confirmed")
            let finalBegins = await transport.beginRequests
            XCTAssertEqual(finalBegins,begins,"A remote resume must never seize a new audiobook lease")
            XCTAssertTrue(downloads.complete(record.book.id))
        }
    }
    @MainActor func testDownloadedResumeStillHonorsImmediateAccessDenial() async throws {
        for status in [401,403,409] {
            let transport = DownloadContractTransport(fail:false,longAudio:true)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
            await downloads.download("book-one")
            for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
            let record = try XCTUnwrap(downloads.records["book-one"])
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            let audio = DownloadPlaybackAudio()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
            defer { books.clear(); music.stop() }
            await books.restore(); books.play(record.book,startingAt:20)
            for _ in 0..<500 where books.manifest == nil || books.position < 20.25 { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertNotNil(books.manifest)
            books.pause(); let paused = books.position, activations = audio.activations
            await transport.denyStateRead(status:status)
            books.resume()
            for _ in 0..<500 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertFalse(books.showsPauseControl); XCTAssertFalse(books.playing)
            XCTAssertEqual(books.position,paused,accuracy:0.01)
            XCTAssertEqual(audio.activations,activations)
            XCTAssertNotNil(books.message)
            XCTAssertTrue(downloads.complete(record.book.id))
        }
    }
    @MainActor func testDownloadedAACSurvivesColdOfflineStartAndReconnectWithoutReplacingAudio() async throws {
        _ = try BookAudioProtocol.aacAudio.get()
        let transport = DownloadContractTransport(fail:false,aacAudio:true)
        let credentials = UITestStore()
        let firstAPI = APIClient(transport:transport,store:credentials)
        try await firstAPI.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let firstDownload = AudiobookDownloads(api:firstAPI,configuration:Self.configuration)
        await firstDownload.download("book-one")
        for _ in 0..<300 where !firstDownload.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(firstDownload.complete("book-one"))
        await transport.setOffline(true)
        // Recreate the credential client, disk download store and player, as a
        // force-quit/relaunch in airplane mode would. No server response is usable.
        let api = APIClient(transport:transport,store:credentials)
        let endpoint = try await api.restore(); XCTAssertNotNil(endpoint)
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.configure()
        let record = try XCTUnwrap(downloads.records["book-one"])
        let file = try XCTUnwrap(downloads.file(record.book,part:try XCTUnwrap(record.book.parts?.first)))
        let audio = try AVAudioFile(forReading:file)
        XCTAssertEqual(audio.fileFormat.sampleRate,24000)
        XCTAssertEqual(audio.fileFormat.channelCount,1)
        XCTAssertEqual(audio.fileFormat.streamDescription.pointee.mFormatID,kAudioFormatMPEG4AAC)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads)
        defer { books.clear(); firstDownload.clear(); music.stop() }
        await books.restore(); books.play(record.book,startingAt:20)
        for _ in 0..<500 where books.position < 21.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,21.25,"A fully downloaded 24-kHz AAC book must sustain playback from a cold offline launch")
        XCTAssertTrue(books.playing); XCTAssertTrue(books.offline); XCTAssertNil(books.message)
        books.pause(); let paused = books.position
        books.resume()
        for _ in 0..<500 where books.position < paused+1.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,paused+1.25,"Offline resume must advance beyond a decoded fragment")
        let beforeReconnect = books.position
        await transport.setOffline(false)
        await books.networkAvailable()
        XCTAssertNotNil(books.manifest); XCTAssertFalse(books.offline)
        XCTAssertGreaterThanOrEqual(books.position,beforeReconnect-0.01,"Reconnecting must retain the local cursor")
        for _ in 0..<500 where books.position < beforeReconnect+1.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,beforeReconnect+1.25,"Acquiring a server session must leave local AAC advancing")
        XCTAssertEqual(downloads.records[record.book.id]?.transferId,record.transferId)
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        books.pause(); let reconnectedPause = books.position
        books.resume()
        for _ in 0..<500 where books.position < reconnectedPause+1.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,reconnectedPause+1.25,"Play after reconnecting must sustain more than one decoded fragment")
        XCTAssertTrue(books.playing); XCTAssertNil(books.message)
        books.pause(); let onlinePause = books.position
        await transport.setOffline(true)
        books.resume()
        for _ in 0..<500 where books.position < onlinePause+1.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,onlinePause+1.25,"Losing service after acquiring a lease must not disable downloaded audio")
        XCTAssertTrue(books.playing); XCTAssertTrue(downloads.complete(record.book.id))
    }
    @MainActor func testPauseCancelsLocalRecoveryWaitingForAudioActivation() async throws {
        let transport = DownloadContractTransport(fail:false,longAudio:true)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let book = try XCTUnwrap(downloads.records["book-one"]?.book)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = RecoveryPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads,player:StalledBookPlayer())
        defer { audio.release(); books.clear(); music.stop() }
        await books.restore(); books.play(book,startingAt:20)
        for _ in 0..<500 where books.preparing || books.manifest == nil { try await Task.sleep(for:.milliseconds(20)) }
        books.checkPlaybackProgress(now:Date().addingTimeInterval(9))
        for _ in 0..<500 where !audio.waiting { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(audio.waiting,"Exercise a suspended recovery, not a completed retry")
        XCTAssertTrue(books.preparing,"Opening includes system audio activation")
        try await Task.sleep(for:.seconds(2))
        XCTAssertTrue(books.preparing,"A pending activation must not be mistaken for a stalled local decoder")
        books.pause(); let paused = books.position
        audio.release()
        try await Task.sleep(for:.milliseconds(150))
        books.receivePlaybackTime(90)
        XCTAssertFalse(books.showsPauseControl); XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
        XCTAssertEqual(books.position,paused,accuracy:0.01,"A cancelled recovery must not restart or rewind the saved place")
        XCTAssertTrue(downloads.complete(book.id))
    }
    @MainActor func testTruncatedDownloadIsNeverReportedComplete() async throws {
        let api = try await makeAPI()
        let downloads = AudiobookDownloads(api:api, configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let book = try XCTUnwrap(downloads.records["book-one"]?.manifest.book)
        let part = try XCTUnwrap(book.parts?.first)
        let file = try XCTUnwrap(downloads.file(book,part:part))
        try Data([1,2,3]).write(to:file)
        XCTAssertFalse(downloads.complete("book-one")); XCTAssertNil(downloads.file(book,part:part))
        downloads.clear(); await api.logout()
    }
    @MainActor func testDevicePlaceRecoveryClearsOldOnlineConflictAndKeepsCachedAudioPlaying() async throws {
        try await verifyDevicePlaceRecovery(holdAcknowledgement:false,moveSyncedPlace:false)
    }
    @MainActor func testDevicePlaceRecoveryWaitsForSaveAndDoesNotAdoptADifferentSyncedPlace() async throws {
        try await verifyDevicePlaceRecovery(holdAcknowledgement:true,moveSyncedPlace:true)
    }
    @MainActor private func verifyDevicePlaceRecovery(holdAcknowledgement: Bool, moveSyncedPlace: Bool) async throws {
        let transport=DownloadContractTransport(fail:false,longAudio:true)
        let api=APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads=AudiobookDownloads(api:api,configuration:Self.configuration)
        await transport.serverPosition(20,stamp:100)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(downloads.complete("book-one"))
        let music=PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let player=StartPositionBookPlayer()
        let books=AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:downloads,player:player)
        let automatic=books.automaticDownloads;books.automaticDownloads=false
        defer { books.automaticDownloads=automatic;books.clear();music.stop();Task { await transport.releaseProgress() } }
        await books.restore()
        await transport.simulateOlderConflictedOnlineCheckpoint()
        books.play(try XCTUnwrap(downloads.records["book-one"]?.book))
        for _ in 0..<500 {
            if books.conflict,books.recoveryBook != nil { break }
            if books.playing { await books.networkAvailable() }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertTrue(books.conflict,"Exercise the cached start followed by a real reconnect conflict")
        let chosen=try XCTUnwrap(books.deviceSavedPosition)
        XCTAssertEqual(chosen,20,accuracy:0.5)
        if moveSyncedPlace { await transport.serverPosition(80,stamp:200) }
        if holdAcknowledgement { await transport.blockProgress() }
        player.clearStarts()
        let choice=Task { await books.keepLocalPosition() }
        if holdAcknowledgement {
            for _ in 0..<500 { if await transport.progressReadWaiting { break };try await Task.sleep(for:.milliseconds(10)) }
            let waiting=await transport.progressReadWaiting
            XCTAssertTrue(waiting)
            XCTAssertFalse(books.playing,"Choosing a position must wait for its durable save acknowledgement")
            let unresolved=await transport.hasOlderConflictedOnlineCheckpoint()
            XCTAssertTrue(unresolved)
            await transport.releaseProgress()
        }
        await choice.value
        for _ in 0..<500 where !books.playing || books.position<=chosen+1 { try await Task.sleep(for:.milliseconds(10)) }
        await books.synchronize(force:true,bookID:"book-one")
        XCTAssertTrue(books.playing,"Acknowledged device-place recovery must keep playing instead of stopping at the next reconnect")
        XCTAssertFalse(books.conflict,books.message ?? "The old online checkpoint reopened the conflict")
        XCTAssertGreaterThan(books.position,chosen+1,"Confirm sustained native audio-clock progress beyond the saved place")
        let starts=player.startPositions
        XCTAssertFalse(starts.isEmpty,"Observe the real native player resuming after acknowledgement")
        for start in starts {
            XCTAssertEqual(start,chosen,accuracy:0.5,"Resume at the selected device place rather than the other saved position")
        }
        let unresolved=await transport.hasOlderConflictedOnlineCheckpoint()
        XCTAssertFalse(unresolved)
        XCTAssertTrue(downloads.complete("book-one"),"Recovery must retain the completed local audio")
        if moveSyncedPlace { XCTAssertTrue(books.savedPlaces(for:"book-one").contains { abs($0.checkpoint.position-80)<0.1 }) }
        if !holdAcknowledgement {
            books.stopForMusic();await books.synchronize(force:true,bookID:"book-one")
            let restoredDownloads=AudiobookDownloads(api:api,configuration:Self.configuration)
            let restored=AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),downloads:restoredDownloads)
            defer { restored.clear() }
            await restored.restore()
            XCTAssertTrue(restoredDownloads.complete("book-one"))
            restored.play(try XCTUnwrap(restoredDownloads.records["book-one"]?.book))
            for _ in 0..<500 where !restored.playing || restored.position<=chosen+1.5 { try await Task.sleep(for:.milliseconds(10)) }
            await restored.networkAvailable()
            XCTAssertTrue(restored.playing,"The resolved checkpoint must stay resolved after store recreation")
            XCTAssertFalse(restored.conflict)
            XCTAssertGreaterThan(restored.position,chosen+1.5)
        }
    }
    @MainActor func testCleanDownloadedCopyAdoptsNewerServerPositionBeforePlayback() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        downloads.checkpoint("book-one",position:0.2,remoteStamp:100)
        await transport.serverPosition(0.4,stamp:200)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
        defer { books.clear(); music.stop() }
        await books.restore(); let stale = try XCTUnwrap(downloads.records["book-one"]?.manifest.book)
        books.play(stale)
        for _ in 0..<500 where audio.activations == 0 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(audio.activations,0)
        XCTAssertEqual(books.position,0.4,accuracy:0.1)
        books.pause()
    }
    @MainActor func testListeningAutomaticallyDownloadsAfterAudioStarts() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        let file = try UITestAudiobookAudio.make()
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books = AudiobookStore(api:api,music:music,audioSession:DownloadPlaybackAudio(),localMedia:{ _,_ in file },downloads:downloads)
        let previous = books.automaticDownloads
        defer { books.automaticDownloads = previous; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        books.automaticDownloads = true
        await books.restore(); let book = try await api.audiobook("book-one")
        books.play(book)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing)
        for _ in 0..<500 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(downloads.complete("book-one"),downloads.errors["book-one"] ?? "Automatic download did not finish")
        let count = await transport.downloadRequests
        XCTAssertEqual(count,1)
    }
    @MainActor func testMarkUnreadKeepsCompletedDownloadAndUpdatesItsDisplayedProgress() async throws {
        let api = try await makeAPI()
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let record = try XCTUnwrap(downloads.records["book-one"])
        let part = try XCTUnwrap(record.manifest.book.parts?.first)
        let file = try XCTUnwrap(downloads.file(record.manifest.book,part:part))
        downloads.checkpoint("book-one",position:1,remoteStamp:100,finished:true)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
        defer { books.clear(); music.stop() }
        await books.restore()
        _ = try await books.markUnread(record.book)
        XCTAssertTrue(downloads.complete("book-one"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        XCTAssertEqual(downloads.records["book-one"]?.book.progress?.currentTime,0)
        XCTAssertEqual(downloads.records["book-one"]?.book.progress?.isFinished,false)
        XCTAssertEqual(audio.activations,0)
    }
    @MainActor func testRemovingDownloadDuringResumeReadFallsThroughToStreaming() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let book = try XCTUnwrap(downloads.records["book-one"]?.book)
        let file = try UITestAudiobookAudio.make()
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file },downloads:downloads)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); await transport.holdNextBookRead(); await transport.holdNextPlay()
        books.play(book)
        await transport.waitForBookRead()
        await books.removeDownload(book.id)
        await transport.releaseBookRead()
        await transport.waitForPlay()
        XCTAssertEqual(audio.activations,0,"Removed local audio must not start before a streaming grant arrives")
        XCTAssertFalse(books.active)
        await transport.releasePlay()
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(audio.activations,0)
        XCTAssertTrue(books.playing,books.message ?? "Streaming did not start")
        XCTAssertFalse(books.offline)
        XCTAssertNotNil(books.manifest)
        XCTAssertFalse(downloads.complete(book.id))
        XCTAssertNil(downloads.records[book.id])
    }
    @MainActor func testMarkUnreadCancelsDownloadedStartupWaitingForResumeRead() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let book = try XCTUnwrap(downloads.records["book-one"]?.book)
        let file = try UITestAudiobookAudio.make()
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file },downloads:downloads)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); await transport.holdNextBookRead()
        books.play(book)
        await transport.waitForBookRead()
        _ = try await books.markUnread(book)
        await transport.releaseBookRead()
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertEqual(audio.activations,0)
        XCTAssertFalse(books.active)
        XCTAssertFalse(books.playing)
        XCTAssertFalse(books.preparing)
        XCTAssertEqual(books.position,0)
        XCTAssertTrue(downloads.complete(book.id))
    }
    @MainActor func testMetadataCorrectionKeepsOfflineAudioButNewMediaNeedsAnUpdate() async throws {
        let api = try await makeAPI()
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        defer { downloads.clear() }
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        let original = try XCTUnwrap(downloads.records["book-one"]?.book)
        let part = try XCTUnwrap(original.parts?.first)
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        var corrected = try XCTUnwrap(JSONSerialization.jsonObject(with:encoder.encode(original)) as? [String:Any])
        corrected["source_revision"] = "corrected-metadata"
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let same = try decoder.decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:corrected))
        XCTAssertTrue(downloads.complete(same)); XCTAssertFalse(downloads.needsUpdate(same))
        XCTAssertNotNil(downloads.file(same,part:part))
        corrected["audio_revision"] = "replacement-audio"
        let changed = try decoder.decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:corrected))
        XCTAssertTrue(downloads.needsUpdate(changed)); XCTAssertFalse(downloads.complete(changed))
        XCTAssertTrue(downloads.complete("book-one"),"The earlier copy remains intact until the user updates it")
        XCTAssertNil(downloads.file(changed,part:part),"Never play earlier audio as the new version")
        downloads.checkpoint("book-one",position:0.4,remoteStamp:10)
        downloads.observeCurrentEdition(changed)
        downloads.observeCurrentEdition(original,readStartedAt:Date().addingTimeInterval(-60))
        let listed = downloads.latestBook(for:original)
        XCTAssertEqual(listed.audioRevision,changed.audioRevision,"A late response from an older details view must not clear a known update")
        XCTAssertEqual(listed.progress?.currentTime,changed.progress?.currentTime,"An old edition's offline position must not become the new edition's progress")
        XCTAssertTrue(downloads.needsUpdate(listed),"The Downloaded shelf must use the same known edition as book details")
        XCTAssertEqual(downloads.records["book-one"]?.lastPosition,0.4)
        XCTAssertNotNil(downloads.file(original,part:part),"Observing an update must retain the original offline audio")
        let restored = AudiobookDownloads(api:api,configuration:Self.configuration)
        defer { restored.clear() }
        await restored.configure()
        XCTAssertTrue(restored.needsUpdate(restored.latestBook(for:original)),"Known updates must survive relaunch")
        XCTAssertTrue(restored.complete("book-one"),"The saved edition remains physically available")
        XCTAssertEqual(restored.records["book-one"]?.lastPosition,0.4)
    }

    @MainActor func testOfflineUnreadSurvivesStoreRecreationAndSynchronizesWithoutPlayback() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        downloads.checkpoint("book-one",position:0.5,remoteStamp:100,finished:false)
        let original = try XCTUnwrap(downloads.records["book-one"]?.book)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession()), audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
        await books.restore(); await transport.setOffline(true)
        _ = try await books.markUnread(original)
        XCTAssertTrue(books.hasPendingReadingState(original.id)); XCTAssertTrue(books.resumeBooks.isEmpty)
        XCTAssertTrue(downloads.complete(original.id)); XCTAssertEqual(audio.activations,0)
        let nextDownloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        let restored = AudiobookStore(api:api,music:music,audioSession:audio,downloads:nextDownloads)
        defer { restored.clear(); books.clear(); music.stop() }
        await restored.restore()
        XCTAssertTrue(restored.hasPendingReadingState(original.id)); XCTAssertTrue(restored.resumeBooks.isEmpty)
        XCTAssertFalse(restored.savedPlaces(for:original.id).isEmpty,"The earlier position is durable before resetting it")
        await transport.setOffline(false); await restored.networkAvailable()
        XCTAssertFalse(restored.hasPendingReadingState(original.id))
        XCTAssertEqual(nextDownloads.records[original.id]?.book.progress?.currentTime,0)
        XCTAssertEqual(audio.activations,0); XCTAssertFalse(restored.active)
        let accepted = await transport.acceptedOfflinePositions
        XCTAssertFalse(accepted.isEmpty); XCTAssertTrue(accepted.allSatisfy { $0 == 0 })
    }

    @MainActor func testExplicitRemoteChoiceNeverFallsBackToTheOldDownloadedPosition() async throws {
        let transport = DownloadContractTransport(fail:false)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let downloads = AudiobookDownloads(api:api,configuration:Self.configuration)
        await downloads.download("book-one")
        for _ in 0..<300 where !downloads.complete("book-one") { try await Task.sleep(for:.milliseconds(20)) }
        downloads.checkpoint("book-one",position:0.5)
        let book = try XCTUnwrap(downloads.records["book-one"]?.book)
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession()), audio = DownloadPlaybackAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,downloads:downloads)
        defer { books.clear(); music.stop() }
        await books.restore(); await transport.setOffline(true)
        books.play(book,useRemote:true)
        for _ in 0..<300 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(books.playing); XCTAssertFalse(books.active); XCTAssertEqual(audio.activations,0)
        XCTAssertTrue(downloads.complete(book.id)); XCTAssertNotNil(books.message)
        XCTAssertEqual(books.savedPlaces(for:book.id).first?.checkpoint.position,0.5)
    }

    @MainActor private func makeAPI(fail: Bool = false, empty: Bool = false) async throws -> APIClient {
        let api = APIClient(transport:DownloadContractTransport(fail:fail, empty:empty), store:UITestStore())
        try await api.login(endpoint:"https://book-download.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        return api
    }
    private static let configuration: @MainActor @Sendable (String) -> URLSessionConfiguration = { _ in
        let value = URLSessionConfiguration.ephemeral; value.protocolClasses = [BookAudioProtocol.self]; return value
    }
}

private actor DownloadContractTransport: HTTPTransport {
    private let base = CallResumeTransitionTransport()
    private var remotePosition = 0.0
    private var remoteStamp = 0.0
    private(set) var downloadRequests = 0
    private(set) var beginRequests = 0
    private(set) var stateRequests = 0
    private var blockedState = false
    private var deniedState: Int?
    private var replacedStateLease = false
    func replaceStateLease() { replacedStateLease = true }
    private var stateWaiter: CheckedContinuation<Void,Never>?
    var stateReadWaiting: Bool { stateWaiter != nil }
    func holdStateRead() { blockedState = true }
    func releaseStateRead() { blockedState = false; stateWaiter?.resume(); stateWaiter = nil }
    func denyStateRead(status: Int) { deniedState = status }
    private var offline = false
    private var modelCheckpointConflict=false
    private var olderOnlineCheckpointConflicted=false
    func simulateOlderConflictedOnlineCheckpoint() { modelCheckpointConflict=true;olderOnlineCheckpointConflicted=true }
    func hasOlderConflictedOnlineCheckpoint() -> Bool { olderOnlineCheckpointConflicted }
    private(set) var acceptedOfflinePositions: [Double] = []
    func setOffline(_ value: Bool) { offline = value }
    func serverPosition(_ position: Double,stamp: Double) { remotePosition = position; remoteStamp = stamp }
    private var holdBookRead = false
    private var bookReadWaiting = false
    private var bookReadWaiter: CheckedContinuation<Void,Never>?
    private var bookReadObserver: CheckedContinuation<Void,Never>?
    func holdNextBookRead() { holdBookRead = true }
    func waitForBookRead() async {
        if bookReadWaiting { return }
        await withCheckedContinuation { bookReadObserver = $0 }
    }
    func releaseBookRead() { bookReadWaiter?.resume(); bookReadWaiter = nil }
    private var holdPlay = false
    private var playWaiting = false
    private var playWaiter: CheckedContinuation<Void,Never>?
    private var playObserver: CheckedContinuation<Void,Never>?
    func holdNextPlay() { holdPlay = true }
    func waitForPlay() async {
        if playWaiting { return }
        await withCheckedContinuation { playObserver = $0 }
    }
    func releasePlay() { playWaiter?.resume(); playWaiter = nil }
    private var blocked = false
    private var waiter: CheckedContinuation<Void,Never>?
    func blockProgress() { blocked = true }
    var progressReadWaiting: Bool { waiter != nil }
    func releaseProgress() { blocked = false; waiter?.resume(); waiter = nil }
    let fail: Bool
    let empty: Bool
    let holdTransfer: Bool
    let longAudio: Bool
    let aacAudio: Bool
    let session = UUID().uuidString.lowercased()
    init(fail: Bool, empty: Bool = false, holdTransfer: Bool = false, longAudio: Bool = false, aacAudio: Bool = false) { self.fail = fail; self.empty = empty; self.holdTransfer = holdTransfer; self.longAudio = longAudio; self.aacAudio = aacAudio }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/audiobooks/state") {
            stateRequests += 1
            if let deniedState { return HTTPResult(status:deniedState,data:Data(#"{"error":{"code":"forbidden","message":"Access denied."}}"#.utf8)) }
            if blockedState { await withCheckedContinuation { stateWaiter = $0 } }
        }
        if offline { throw URLError(.notConnectedToInternet) }
        if modelCheckpointConflict {
            let payload=request.httpBody.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] } ?? [:]
            if path.hasSuffix("/audiobooks/play") {
                if payload["use_remote"] as? Bool == true { olderOnlineCheckpointConflicted=false }
                else if olderOnlineCheckpointConflicted {
                    return HTTPResult(status:409,data:Data(#"{"error":{"code":"audiobook_conflict","message":"An older online checkpoint still conflicts."}}"#.utf8))
                }
            }
            if path.hasSuffix("/audiobooks/progress"),olderOnlineCheckpointConflicted {
                return HTTPResult(status:409,data:Data(#"{"error":{"code":"audiobook_conflict","message":"An older online checkpoint still conflicts."}}"#.utf8))
            }
        }
        if path.hasSuffix("/offline-progress"), let data = request.httpBody,
           let value = try JSONSerialization.jsonObject(with:data) as? [String:Any], let position = value["position"] as? Double { acceptedOfflinePositions.append(position) }
        if blocked && (path.hasSuffix("/offline-progress") || path.hasSuffix("/native/playback")) { await withCheckedContinuation { waiter = $0 } }
        if modelCheckpointConflict, path.hasSuffix("/offline-progress") || path.hasSuffix("/audiobooks/progress"),
           let data=request.httpBody,let value=try JSONSerialization.jsonObject(with:data) as? [String:Any],let position=value["position"] as? Double {
            remotePosition=position;remoteStamp += 1
        }
        let object: [String:Any]
        if path.hasSuffix("capabilities") {
            object = ["server_id":"book-download-test", "features":["rotating_refresh","refresh_recovery_v1","native_media_manifest_v1","native_catalog_v1","native_playback_v1"]]
        } else if path.hasSuffix("sessions") || path.hasSuffix("refresh") {
            object = ["access_token":"fixture", "refresh_token":"fixture", "expires_in":3600,"refresh_expires_in":86400,"session_id":session]
        } else if path.hasSuffix("/audiobooks/download") || path.hasSuffix("/audiobooks/play") || path.contains("/audiobooks/book/") {
            if path.hasSuffix("/download") { downloadRequests += 1 }
            if path.hasSuffix("/play") { beginRequests += 1 }
            if path.hasSuffix("/play"), holdPlay {
                holdPlay = false
                await withCheckedContinuation { playWaiter = $0; playWaiting = true; playObserver?.resume(); playObserver = nil }
                playWaiting = false
            }
            let lease = String(repeating:fail ? "b" : empty ? "c" : holdTransfer ? "d" : aacAudio ? "f" : longAudio ? "e" : "a", count:43)
            let duration = longAudio || aacAudio ? 120 : 1
            let bytes = aacAudio ? try BookAudioProtocol.aacAudio.get().count : longAudio ? BookAudioProtocol.longAudio.count : BookAudioProtocol.audio.count
            let book: [String:Any] = ["id":"book-one","library_id":"books","title":"Downloaded story","author":"Author","narrator":"Reader","series":"","description":"","cover":"/api/v1/audiobooks/cover/book-one","source_revision":"fixture","audio_revision":"fixture-audio","duration":duration,
                "parts":[["index":0,"start":0,"duration":duration,"size_bytes":bytes,"mime":aacAudio ? "audio/mp4" : "audio/wav","url":"/api/v1/audiobooks/stream/"+lease+"/0"]],"chapters":[["title":"Chapter","start":0,"end":duration]],"progress":["currentTime":remotePosition,"lastUpdate":remoteStamp,"isFinished":false]]
            if path.contains("/book/"), holdBookRead {
                holdBookRead = false
                await withCheckedContinuation { bookReadWaiter = $0; bookReadWaiting = true; bookReadObserver?.resume(); bookReadObserver = nil }
                bookReadWaiting = false
            }
            object = path.contains("/book/") ? book : ["book":book,"position":remotePosition,"lease":lease,"revision":0,"preferences":["visible":true,"continuous":false,"speed":1,"back_seconds":30,"forward_seconds":30]]
        } else if path.hasSuffix("/audiobooks/status") {
            object = ["enabled":true,"preferences":["visible":true,"continuous":false,"speed":1,"back_seconds":30,"forward_seconds":30]]
        } else if path.hasSuffix("/audiobooks/state") {
            object = ["active":true,"book_id":"book-one","lease":String(repeating:replacedStateLease ? "z" : aacAudio ? "f" : longAudio ? "e" : "a",count:43),"position":remotePosition,
                "preferences":["visible":true,"continuous":false,"speed":1,"back_seconds":30,"forward_seconds":30],"queue":[]]
        } else if path.hasSuffix("/offline-progress") || path.hasSuffix("/audiobooks/progress") { object = ["saved":true,"pending":false,"active":true,"remote_stamp":remoteStamp] }
        else if !path.contains("/audiobooks/") { return try await base.send(request) }
        else { object = ["ok":true] }
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:object))
    }
}

private actor AdvisoryBookTransport: HTTPTransport {
    private let base = DownloadContractTransport(fail:false)
    private let singlePartByteCount: Int?
    private var edition = "fixture"
    private var failHeldGrant = false
    private var heldGrant: CheckedContinuation<Void, Never>?
    var grantFailureWaiting: Bool { heldGrant != nil }
    func replaceEdition() { edition = "replacement" }
    func holdNextGrantFailure() { failHeldGrant = true }
    func releaseGrantFailure() { heldGrant?.resume(); heldGrant = nil }
    init(singlePartByteCount: Int? = nil) { self.singlePartByteCount = singlePartByteCount }
    private(set) var downloadRequests = 0
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/audiobooks/download") == true, failHeldGrant {
            failHeldGrant = false
            await withCheckedContinuation { heldGrant = $0 }
            return HTTPResult(status: 403, data: Data(#"{"error":{"code":"download_unavailable","message":"Download unavailable."}}"#.utf8))
        }
        let result = try await base.send(request)
        guard let path = request.url?.path,
              path.hasSuffix("/audiobooks/download") || path.contains("/audiobooks/book/") else { return result }
        let isDownload = path.hasSuffix("/download")
        if isDownload { downloadRequests += 1 }
        let input = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] }
        let id = input?["book_id"] as? String ?? request.url?.lastPathComponent ?? "book-one"
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with:result.data) as? [String:Any])
        var book = isDownload ? try XCTUnwrap(object["book"] as? [String:Any]) : object
        let lease = String(repeating:"a",count:43)
        book["id"] = id; book["duration"] = 360
        book["source_revision"] = edition; book["audio_revision"] = edition + "-audio"
        book["parts"] = (0..<(singlePartByteCount == nil ? 3 : 1)).map { index -> [String:Any] in
            ["index":index,"start":index*120,"duration":120,"size_bytes":singlePartByteCount ?? BookAudioProtocol.audio.count,
             "mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+lease+"/"+String(index)]
        }
        if isDownload { object["book"] = book } else { object = book }
        return HTTPResult(status:result.status,data:try JSONSerialization.data(withJSONObject:object))
    }
}

private final class AdvisoryBookProbe: @unchecked Sendable {
    let key = UUID().uuidString
    let hold: Bool
    private let lock = NSLock()
    private var requested: [Int] = []
    private var stoppedCount = 0
    private var finishers: [UUID:@Sendable () -> Void] = [:]
    init(hold: Bool) { self.hold = hold }
    var requests: [Int] { lock.lock(); defer { lock.unlock() }; return requested }
    var stopped: Int { lock.lock(); defer { lock.unlock() }; return stoppedCount }
    func started(_ index: Int) { lock.lock(); defer { lock.unlock() }; requested.append(index) }
    func stop() { lock.lock(); defer { lock.unlock() }; stoppedCount += 1 }
    func holdTransfer(_ id: UUID, finish: @escaping @Sendable () -> Void) { lock.lock(); defer { lock.unlock() }; finishers[id] = finish }
    func cancel(_ id: UUID) { lock.lock(); defer { lock.unlock() }; finishers[id] = nil }
    func finishHeldTransfers() {
        lock.lock(); let callbacks = Array(finishers.values); finishers.removeAll(); lock.unlock()
        for finish in callbacks { finish() }
    }
}

private final class AdvisoryBookRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var probes: [String:AdvisoryBookProbe] = [:]
    func add(_ probe: AdvisoryBookProbe) { lock.lock(); defer { lock.unlock() }; probes[probe.key] = probe }
    func remove(_ key: String) { lock.lock(); defer { lock.unlock() }; probes.removeValue(forKey:key) }
    func probe(_ key: String) -> AdvisoryBookProbe? { lock.lock(); defer { lock.unlock() }; return probes[key] }
}

private final class AdvisoryBookProtocol: URLProtocol, @unchecked Sendable {
    static let registry = AdvisoryBookRegistry()
    private var probe: AdvisoryBookProbe?
    private let transfer = UUID()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "book-download.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let key = request.value(forHTTPHeaderField:"X-Advisory-Fixture"),
              let probe = Self.registry.probe(key), let index = Int(url.lastPathComponent) else {
            client?.urlProtocol(self,didFailWithError:URLError(.badURL)); return
        }
        self.probe = probe; probe.started(index)
        let bytes = BookAudioProtocol.audio
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"audio/wav","Content-Length":String(bytes.count)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if probe.hold {
            probe.holdTransfer(transfer) { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self,didLoad:Data(bytes.suffix(bytes.count-bytes.count/2)))
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        client?.urlProtocol(self,didLoad:probe.hold ? Data(bytes.prefix(bytes.count/2)) : bytes)
        if !probe.hold { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() { probe?.cancel(transfer); probe?.stop() }
}

/// Real URLSession download delegates receive deterministic audio and HTTP errors.
/// The application still validates the enrolled HTTPS origin and opaque grant path.
private final class BookAudioProtocol: URLProtocol, @unchecked Sendable {
    static let audio = makeAudio(seconds:1)
    static let longAudio = makeAudio(seconds:120)
    static let aacAudio = Result { try makeAACAudio() }
    private static func makeAACAudio() throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".m4a")
        defer { try? FileManager.default.removeItem(at:file) }
        let format = AVAudioFormat(standardFormatWithSampleRate:24000,channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000)!
        buffer.frameLength = 24000
        buffer.floatChannelData![0].initialize(repeating:0,count:24000)
        var writer: AVAudioFile? = try AVAudioFile(forWriting:file,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,
            AVSampleRateKey:24000,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:48000])
        for _ in 0..<120 { try writer?.write(from:buffer) }
        writer = nil // Finalize the MPEG-4 container before the download reads it.
        return try Data(contentsOf:file)
    }
    private static func makeAudio(seconds: Int) -> Data {
        var data = Data()
        func text(_ value: String) { data.append(contentsOf:value.utf8) }
        func u16(_ value: UInt16) { var n = value.littleEndian; withUnsafeBytes(of:&n) { data.append(contentsOf:$0) } }
        func u32(_ value: UInt32) { var n = value.littleEndian; withUnsafeBytes(of:&n) { data.append(contentsOf:$0) } }
        let payload = 16000 * seconds
        text("RIFF"); u32(UInt32(payload+36)); text("WAVEfmt "); u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16); text("data"); u32(UInt32(payload))
        data.append(Data(repeating:0,count:payload)); return data
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "book-download.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let failed = url.path.contains(String(repeating:"b",count:43))
        let aac = url.path.contains(String(repeating:"f",count:43))
        let bytes = failed || url.path.contains(String(repeating:"c",count:43)) ? Data() : aac ? (try? Self.aacAudio.get()) ?? Data() : url.path.contains(String(repeating:"e",count:43)) ? Self.longAudio : Self.audio
        let response = HTTPURLResponse(url:url,statusCode:failed ? 503 : 200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":aac ? "audio/mp4" : "audio/wav","Content-Length":String(bytes.count)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if url.path.contains(String(repeating:"d",count:43)) {
            client?.urlProtocol(self,didLoad:Data(bytes.prefix(bytes.count/2))); return
        }
        client?.urlProtocol(self,didLoad:bytes); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor private final class DownloadPlaybackAudio: PlaybackAudioSession {
    var activations = 0
    func activate() async throws { activations += 1 }
    func deactivate() async throws {}
    func invalidate() {}
}

/// Simulate a decoder that accepts a seek/play request but never advances.
/// A real replacement AVPlayer must play the same downloaded WAV after recovery.
private final class StalledBookPlayer: AVPlayer, @unchecked Sendable {
    override var rate: Float { get { super.rate } set { super.rate = 0 } }
    override func playImmediately(atRate rate: Float) { super.pause() }
}

/// Record the native audio position before playback starts, then play normally.
/// Reading it after awaited synchronization also includes real audio advancement
/// while the simulator schedules the test, which is not a changed saved place.
private final class StartPositionBookPlayer: AVPlayer, @unchecked Sendable {
    private let startsLock=NSLock()
    private var starts: [Double]=[]
    var startPositions: [Double] { startsLock.lock(); defer { startsLock.unlock() }; return starts }
    func clearStarts() { startsLock.lock(); defer { startsLock.unlock() }; starts=[] }
    override var rate: Float {
        get { super.rate }
        set {
            if newValue>0,super.rate==0 {
                let position=super.currentTime().seconds
                startsLock.lock(); starts.append(position); startsLock.unlock()
            }
            super.rate=newValue
        }
    }
}

@MainActor private final class RecoveryPlaybackAudio: PlaybackAudioSession {
    private var activations = 0
    private var continuation: CheckedContinuation<Void,Never>?
    var waiting: Bool { continuation != nil }
    func activate() async throws {
        activations += 1
        if activations > 1 { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { continuation?.resume(); continuation = nil }
    func deactivate() async throws {}
    func invalidate() {}
}

@MainActor private final class HeldDownloadTaskEnumeration {
    var hold = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    var waiting: Bool { !continuations.isEmpty }
    var waitingCount: Int { continuations.count }
    func tasks(_ session: URLSession) async -> [URLSessionTask] {
        let result = await session.allTasks
        if hold { await withCheckedContinuation { continuations.append($0) } }
        return result
    }
    func release() {
        hold = false
        let waiting = continuations; continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}
