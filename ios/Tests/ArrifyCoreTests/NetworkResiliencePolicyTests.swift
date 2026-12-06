import XCTest
@testable import ArrifyCore

final class NetworkResiliencePolicyTests: XCTestCase {
    func testAdaptiveBufferSerializationMatchesServerContractFixture() throws {
        let report = BufferReport(items: (1...64).map { BufferEntry(id: $0, loadedBytes: 4, totalBytes: 4, state: "ready") },
                                  playerSeconds: 12, limitBytes: 1024 << 20, residentBytes: 260)
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(report)) as? NSDictionary)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("contracts/fixtures/native-buffer-v2.json"))) as? NSDictionary)
        XCTAssertEqual(encoded, expected, "Swift serialization must match the actual server acceptance fixture")
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let wifi = ResiliencePath(.wifi)
    func prediction(_ lead: Double = 120, duration: Double = 600, confidence: NetworkPrediction.Level = .high) -> NetworkPrediction {
        NetworkPrediction(start: now.addingTimeInterval(lead), duration: duration, impact: .high, confidence: confidence)
    }
    func plan(_ policy: inout NetworkResiliencePolicy, options: NetworkResilienceOptions = .init(),
              path: ResiliencePath? = nil, lowPower: Bool = false, lowBattery: Bool = false, at: Date? = nil,
              readyPrefix: Int = 0) -> PredictiveCachePlan {
        policy.plan(options: options, path: path ?? wifi, lowPower: lowPower, lowBattery: lowBattery, now: at ?? now, readyPrefix: readyPrefix)
    }
    func testHighConfidenceUsesMinutesAndDoesNotSumOverlappingOutages() {
        var policy = NetworkResiliencePolicy()
        policy.replacePredictions([prediction(), prediction(180, duration: 600)], at: now)
        let result = plan(&policy)
        XCTAssertEqual(result.mode, .preparing); XCTAssertEqual(result.windowCount, 64)
        XCTAssertEqual(result.targetSeconds, 900); XCTAssertTrue(result.deferNonessential)
        XCTAssertEqual(result.byteLimit, 512 << 20)
    }
    func testLowConfidenceTimingOrDurationAndLowImpactNeverExpand() {
        for axis in 0..<4 {
            var value = prediction()
            switch axis { case 0: value.confidence = .medium; case 1: value.timingConfidence = .low; case 2: value.durationConfidence = .low; default: value.impact = .low }
            var policy = NetworkResiliencePolicy(); policy.replacePredictions([value], at: now)
            XCTAssertEqual(plan(&policy).windowCount, 4)
        }
    }
    func testFarPredictionBecomesEligibleAtDeadlineWithoutPolling() {
        var policy = NetworkResiliencePolicy(); policy.replacePredictions([prediction(900)], at: now)
        let initial = plan(&policy)
        XCTAssertEqual(initial.mode, .baseline); XCTAssertEqual(initial.nextEvaluation, now.addingTimeInterval(300))
        XCTAssertEqual(plan(&policy, at: now.addingTimeInterval(300)).mode, .preparing)
    }
    func testReplacementWithdrawalAndExpiryDoNotRetainOldExpansion() {
        var policy = NetworkResiliencePolicy(); policy.replacePredictions([prediction()], at: now)
        XCTAssertEqual(plan(&policy).mode, .preparing)
        policy.replacePredictions([], at: now)
        XCTAssertEqual(plan(&policy).mode, .cooldown)
        XCTAssertEqual(plan(&policy, at: now.addingTimeInterval(31)).mode, .baseline)
        policy.replacePredictions([prediction(0, duration: 60)], at: now)
        XCTAssertEqual(plan(&policy).mode, .degraded)
        XCTAssertEqual(plan(&policy, at: now.addingTimeInterval(61)).mode, .cooldown)
        XCTAssertTrue(policy.predictions.isEmpty)
    }
    func testInvalidValuesAndPredictionFloodAreBounded() {
        var policy = NetworkResiliencePolicy()
        policy.replacePredictions([prediction(duration: .nan), prediction(duration: .infinity), prediction(duration: -1), prediction(-500, duration: 30)], at: now)
        XCTAssertTrue(policy.predictions.isEmpty)
        policy.replacePredictions(Array(repeating: prediction(duration: 3600), count: 1000), at: now)
        XCTAssertEqual(policy.predictions.count, 32); XCTAssertEqual(plan(&policy).targetSeconds, 2700)
    }
    func testHealthyUnmeteredTransfersFillBudgetAfterTwoSamples() {
        var policy = NetworkResiliencePolicy(); policy.pathChanged(wifi, at: now)
        policy.transfer(bytes: 2_000_000, seconds: 1, at: now)
        XCTAssertEqual(plan(&policy).mode, .baseline)
        policy.transfer(bytes: 2_000_000, seconds: 1, at: now)
        XCTAssertEqual(plan(&policy).mode, .fill)
        var options = NetworkResilienceOptions(); options.cacheSize = .large
        XCTAssertEqual(plan(&policy, options: options).byteLimit, 1024 << 20)
        policy.transfer(bytes: 2_000_000, seconds: 10, at: now)
        XCTAssertEqual(plan(&policy).mode, .cooldown)
    }
    func testVerifiedBaselineAdmitsUsefulWorkWithoutSpeedSamples() {
        var policy = NetworkResiliencePolicy()
        XCTAssertEqual(plan(&policy, readyPrefix: 3).windowCount, 4)
        XCTAssertEqual(plan(&policy, readyPrefix: 4).windowCount, 5)
        for _ in 0..<10 { XCTAssertEqual(plan(&policy, readyPrefix: 4).windowCount, 5) }
        XCTAssertEqual(plan(&policy, readyPrefix: 5).windowCount, 6)
        XCTAssertEqual(plan(&policy, readyPrefix: .max).windowCount, 64)
        XCTAssertNil(policy.bytesPerSecond, "Useful admission must not fabricate a network probe or throughput sample")
    }
    func testSlowerUsefulTransfersGrowAfterCooldownWithoutRetractingAdmittedWork() {
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        let cellular = ResiliencePath(.cellular, expensive: true)
        var policy = NetworkResiliencePolicy()
        XCTAssertEqual(plan(&policy, options: options, path: cellular, readyPrefix: 4).windowCount, 5)
        policy.transfer(bytes: 2_000_000, seconds: 8, at: now)
        let cooling = plan(&policy, options: options, path: cellular, readyPrefix: 5)
        XCTAssertEqual(cooling.mode, .cooldown)
        XCTAssertEqual(cooling.windowCount, 5, "A slow completion cannot discard the admitted useful window")
        let next = plan(&policy, options: options, path: cellular, at: now.addingTimeInterval(31), readyPrefix: 5)
        XCTAssertEqual(next.windowCount, 6)
        XCTAssertEqual(next.byteLimit, options.cacheSize.bytes)
    }
    func testCachedBaselineCannotOverrideExpansionRestrictions() {
        for constraint in ["cellularOff", "constrained", "lowPower", "lowBattery", "cacheOff"] {
            var options = NetworkResilienceOptions(); options.cellularPrefetch = constraint != "cellularOff"
            if constraint == "cacheOff" { options.cacheSize = .off }
            var policy = NetworkResiliencePolicy()
            let result = plan(&policy, options: options,
                path: .init(.cellular, expensive: true, constrained: constraint == "constrained"),
                lowPower: constraint == "lowPower", lowBattery: constraint == "lowBattery", readyPrefix: 64)
            XCTAssertLessThanOrEqual(result.windowCount, 4, constraint)
            if ["cellularOff", "constrained", "cacheOff"].contains(constraint) { XCTAssertFalse(result.allowDownloads, constraint) }
        }
    }
    func testCellularPreferencesExpensiveAndConstrainedPaths() {
        for path in [ResiliencePath(.cellular, expensive: true), ResiliencePath(.wifi, expensive: true), ResiliencePath(.wifi, constrained: true), ResiliencePath(.unavailable), ResiliencePath()] {
            var policy = NetworkResiliencePolicy(); policy.replacePredictions([prediction()], at: now)
            XCTAssertFalse(plan(&policy, path: path).allowDownloads)
        }
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        var policy = NetworkResiliencePolicy(); policy.replacePredictions([prediction()], at: now)
        XCTAssertEqual(plan(&policy, options: options, path: .init(.cellular, expensive: true)).mode, .preparing)
        XCTAssertFalse(plan(&policy, options: options, path: .init(.cellular, constrained: true)).allowDownloads)
    }
    func testHealthyCellularOptInFillsAfterTwoObservedTransfers() {
        for expensive in [false, true] {
            let cellular = ResiliencePath(.cellular, expensive: expensive)
            var options = NetworkResilienceOptions(); options.cellularPrefetch = true
            options.cacheSize = .large
            var policy = NetworkResiliencePolicy(); policy.pathChanged(cellular, at: now)
            XCTAssertEqual(plan(&policy, options: options, path: cellular).windowCount, 4)
            policy.transfer(bytes: 2_000_000, seconds: 1, at: now)
            XCTAssertEqual(plan(&policy, options: options, path: cellular).mode, .baseline)
            policy.transfer(bytes: 2_000_000, seconds: 1, at: now)
            let expanded = plan(&policy, options: options, path: cellular)
            XCTAssertEqual(expanded.mode, .fill)
            XCTAssertEqual(expanded.windowCount, 64)
            XCTAssertEqual(expanded.byteLimit, MusicCacheSize.large.bytes)
            XCTAssertNil(expanded.targetSeconds, "Healthy fill uses the selected capacity, not a prediction duration")

            options.cellularPrefetch = false
            XCTAssertFalse(plan(&policy, options: options, path: cellular).allowDownloads,
                           "Revoking cellular permission must stop work despite healthy measurements")
        }
    }
    func testHealthyCellularCannotOverrideDataPowerOrCacheRestrictions() {
        let cellular = ResiliencePath(.cellular, expensive: true)
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        for restriction in ["disabled", "constrained", "lowPower", "lowBattery", "cacheOff"] {
            var restrictedOptions = options
            let path = ResiliencePath(.cellular, expensive: true, constrained: restriction == "constrained")
            var policy = NetworkResiliencePolicy(); policy.pathChanged(path, at: now)
            for _ in 0..<2 { policy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
            if restriction == "disabled" { restrictedOptions.cellularPrefetch = false }
            if restriction == "cacheOff" { restrictedOptions.cacheSize = .off }
            let result = plan(&policy, options: restrictedOptions, path: path,
                              lowPower: restriction == "lowPower", lowBattery: restriction == "lowBattery")
            XCTAssertNotEqual(result.mode, .fill, restriction)
            XCTAssertLessThanOrEqual(result.windowCount, 4, restriction)
            if ["disabled", "constrained", "cacheOff"].contains(restriction) {
                XCTAssertFalse(result.allowDownloads, restriction)
            }
        }
        var expensiveWifi = NetworkResiliencePolicy()
        let hotspot = ResiliencePath(.wifi, expensive: true)
        expensiveWifi.pathChanged(hotspot, at: now)
        for _ in 0..<2 { expensiveWifi.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        XCTAssertEqual(plan(&expensiveWifi, options: options, path: hotspot).mode, .baseline,
                       "The cellular change must not broaden unrelated expensive paths")
        var defaultPolicy = NetworkResiliencePolicy(); defaultPolicy.pathChanged(cellular, at: now)
        for _ in 0..<2 { defaultPolicy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        XCTAssertFalse(plan(&defaultPolicy, path: cellular).allowDownloads)
    }
    func testCellularExpansionRequiresFreshPathMeasurementsAndRespectsSlowTransferCooldown() {
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        var policy = NetworkResiliencePolicy(); policy.pathChanged(wifi, at: now)
        for _ in 0..<2 { policy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        XCTAssertEqual(plan(&policy, options: options).mode, .fill)
        let cellular = ResiliencePath(.cellular, expensive: true)
        XCTAssertEqual(plan(&policy, options: options, path: cellular).mode, .baseline,
                       "Wi-Fi throughput is not evidence of cellular throughput")
        for _ in 0..<2 { policy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        XCTAssertEqual(plan(&policy, options: options, path: cellular).mode, .fill)
        policy.transfer(bytes: 2_000_000, seconds: 10, at: now)
        XCTAssertEqual(plan(&policy, options: options, path: cellular).mode, .cooldown)
        for _ in 0..<2 { policy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        XCTAssertEqual(plan(&policy, options: options, path: cellular).mode, .cooldown)
        XCTAssertEqual(plan(&policy, options: options, path: cellular, at: now.addingTimeInterval(31)).mode, .fill)
    }
    func testPowerConstraintsOffAndIndependentSwitches() {
        var policy = NetworkResiliencePolicy(); policy.replacePredictions([prediction()], at: now)
        XCTAssertEqual(plan(&policy, lowPower: true).windowCount, 4)
        XCTAssertEqual(plan(&policy, lowBattery: true).windowCount, 4)
        var options = NetworkResilienceOptions(); options.predictions = false
        XCTAssertEqual(plan(&policy, options: options).mode, .baseline)
        options.predictions = true; options.multipath = false
        XCTAssertEqual(plan(&policy, options: options).mode, .preparing)
        options.cacheSize = .off
        XCTAssertFalse(plan(&policy, options: options).allowDownloads)
        XCTAssertEqual(plan(&policy, options: options).byteLimit, 0)
    }
    func testRestorationDiscardsPredictionAndPathRestorationUsesCooldown() {
        var policy = NetworkResiliencePolicy()
        policy.pathChanged(.init(.unavailable), at: now); policy.pathChanged(wifi, at: now)
        XCTAssertEqual(plan(&policy).mode, .cooldown)
        policy = NetworkResiliencePolicy()
        XCTAssertEqual(plan(&policy).mode, .baseline); XCTAssertTrue(policy.predictions.isEmpty)
    }
    func testCoverageStopsAtMissingOrUnknownAndRespectsSpeedAndBackwardSeek() {
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [600, 600, 600], ready: [true,true,true], position: 300, rate: 1.5), 1000)
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [600, nil, 600], ready: [true,true,true], position: 300), 300)
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [600,600], ready: [false,true]), 0)
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [.nan,600], ready: [true,true]), 0)
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [600], ready: [true], position: 10), 590)
        XCTAssertEqual(CachedAudioCoverage.seconds(durations: [600], ready: [true], rate: 0), 0)
    }
    func testMultipathCannotBroadenEndpointsOrRemoteAuthorization() {
        let publicAddress = "https://music.example.com"
        XCTAssertTrue(MultipathPolicy.eligible(URL(string: publicAddress + "/media")!, publicAddress: publicAddress, homeAddress: nil))
        for address in ["http://music.example.com", "https://other.example.com", "https://music.example.com:444", "https://192.168.1.2", "https://host.local", "https://[::1]"] {
            XCTAssertFalse(MultipathPolicy.eligible(URL(string: address)!, publicAddress: publicAddress, homeAddress: nil))
        }
        XCTAssertFalse(MultipathPolicy.eligible(URL(string: publicAddress)!, publicAddress: publicAddress, homeAddress: publicAddress))
        XCTAssertEqual(MultipathPolicy.command(path: "/api/v1/native/playback", method: "POST"), .interactive)
        for path in ["/api/v1/native/refresh", "/api/v1/native/server-proof", "/api/v1/native/local-presence", "/api/v1/native/remote-media", "/api/v1/artwork/1"] {
            XCTAssertEqual(MultipathPolicy.command(path: path, method: "POST"), .none)
        }
    }
    func testNewDiagnosticsRemoveSensitiveFieldsAndDistinguishNegotiation() {
        let safe = PlaybackDiagnosticSanitizer.event("network-metrics policy=handover multipath=false cellular=true host=private.example token=secret subflow=192.0.2.1")
        XCTAssertEqual(safe, "network-metrics policy=handover multipath=false cellular=true")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("prediction-summary confidence=high impact=medium seconds=120 duration=600 location=1,2"), "prediction-summary confidence=high impact=medium seconds=120 duration=600")
    }
}
