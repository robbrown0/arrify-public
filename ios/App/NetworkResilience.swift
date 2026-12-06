import Foundation
import Observation
import UIKit
import ArrifyCore
#if canImport(WirelessInsights) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
import WirelessInsights
#endif

enum NetworkResilienceSettings {
    static var current: NetworkResilienceOptions {
        let defaults = UserDefaults.standard
        var value = NetworkResilienceOptions()
        value.multipath = defaults.object(forKey: "network.multipath") as? Bool ?? true
        value.predictions = defaults.object(forKey: "network.predictions") as? Bool ?? true
        value.cellularPrefetch = defaults.bool(forKey: "network.cellularPrefetch")
        value.cacheSize = MusicCacheSize(rawValue: defaults.string(forKey: "network.cacheSize") ?? "") ?? .medium
        return value
    }
    static func save(_ value: NetworkResilienceOptions) {
        let defaults = UserDefaults.standard
        defaults.set(value.multipath, forKey: "network.multipath")
        defaults.set(value.predictions, forKey: "network.predictions")
        defaults.set(value.cellularPrefetch, forKey: "network.cellularPrefetch")
        defaults.set(value.cacheSize.rawValue, forKey: "network.cacheSize")
    }
}

enum PredictionSourceError: Error { case unsupported, unavailable }
typealias PredictionConsumer = @MainActor @Sendable ([NetworkPrediction]) -> Void
typealias PredictionSubscription = @MainActor @Sendable (@escaping PredictionConsumer) async throws -> Void

/// Owned once by the playback coordinator. No polling, background assertion,
/// endpoint changes or playback commands originate from this advisory component.
@MainActor @Observable final class NetworkResilience {
    var options: NetworkResilienceOptions { didSet {
        NetworkResilienceSettings.save(options); subscriptionChanged(); refresh(force: true)
    } }
    private(set) var plan = PredictiveCachePlan()
    private(set) var path = ResiliencePath()
    private(set) var measurementTicket = UUID()
    private(set) var predictionStatus = "Waiting for supported cellular predictions"
    var onPlan: ((PredictiveCachePlan) -> Void)?
    var readyCachedPrefix: (() -> Int)?
    var onTransfer: ((Int64, Double) -> Void)?
    @ObservationIgnored private var policy = NetworkResiliencePolicy()
    @ObservationIgnored private let subscribe: PredictionSubscription
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var executable = true
    @ObservationIgnored private var unsupported = false
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var previousBatteryMonitoring = false
    init(options: NetworkResilienceOptions = NetworkResilienceSettings.current,
         subscribe: @escaping PredictionSubscription = NetworkResilience.systemPredictions) {
        self.options = options; self.subscribe = subscribe
    }
    deinit { task?.cancel(); deadline?.cancel() }
    func start() {
        guard !started else { return }; started = true
        measurementTicket = UUID()
        previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        subscriptionChanged(); refresh()
    }
    func stop() {
        started = false; generation = UUID(); task?.cancel(); deadline?.cancel(); deadline = nil
        measurementTicket = UUID()
        policy = NetworkResiliencePolicy(); path = ResiliencePath()
        UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
    }
    func executionAllowed(_ allowed: Bool) {
        guard executable != allowed else { return }
        executable = allowed; subscriptionChanged(); refresh()
    }
    func networkChanged(_ value: ResiliencePath) {
        if value != path { measurementTicket = UUID() }
        path = value; policy.pathChanged(value, at: Date()); subscriptionChanged(); refresh()
    }
    func measuredTransfer(bytes: Int64, seconds: Double, ticket: UUID) {
        guard started, ticket == measurementTicket else { return }
        measuredTransfer(bytes: bytes, seconds: seconds)
    }
    func measuredTransfer(bytes: Int64, seconds: Double) {
        policy.transfer(bytes: bytes, seconds: seconds, at: Date()); refresh()
    }
    private func subscriptionChanged() {
        let allowed = started && executable && options.predictions && options.cacheSize != .off && !unsupported
        if !allowed {
            generation = UUID(); task?.cancel()
            policy.replacePredictions([], at: Date())
            predictionStatus = unsupported ? "Predictions unavailable on this device" : "Predictions inactive"
            return
        }
        // A cancelled subscription must finish before another starts, even if
        // the underlying provider is slow to respond to cancellation.
        guard task == nil, Date() >= retryAfter else { return }
        let ticket = UUID(); generation = ticket
        let subscribe = subscribe
        predictionStatus = "Waiting for cellular predictions"
        PlaybackDiagnostics.event("prediction-subscription state=started")
        task = Task { [weak self] in
            do {
                try await subscribe { [weak self] predictions in
                    guard let self, self.generation == ticket, !Task.isCancelled else { return }
                    self.failures = 0; self.retryAfter = .distantPast
                    self.policy.replacePredictions(predictions, at: Date())
                    self.predictionStatus = predictions.isEmpty ? "No current cellular predictions" : "Cellular prediction received"
                    PlaybackDiagnostics.event("prediction-received pending=\(predictions.count)")
                    for prediction in predictions.prefix(4) where prediction.credible(at: Date()) {
                        PlaybackDiagnostics.event("prediction-summary seconds=\(max(0,prediction.start.timeIntervalSinceNow).rounded()) duration=\(prediction.duration.rounded()) confidence=high impact=\(prediction.impact == .high ? "high" : "medium")")
                    }
                    self.refresh()
                }
            } catch {
                guard let self, self.generation == ticket, !Task.isCancelled else {
                    self?.subscriptionFinished(ticket); return
                }
                if case PredictionSourceError.unsupported = error { self.unsupported = true }
            }
            self?.subscriptionFinished(ticket)
        }
    }
    private func subscriptionFinished(_ ticket: UUID) {
        task = nil
        if generation == ticket {
            policy.replacePredictions([], at: Date())
            failures = min(4, failures + 1)
            retryAfter = Date().addingTimeInterval(min(300, 30 * pow(2, Double(failures - 1))))
            predictionStatus = unsupported ? "Predictions unavailable on this device" : "Predictions temporarily unavailable"
            PlaybackDiagnostics.event("prediction-subscription state=\(unsupported ? "unsupported" : "unavailable")")
        } else { subscriptionChanged() }
        refresh()
    }
    func refresh(force: Bool = false) {
        guard started else { return }
        let now = Date(), battery = UIDevice.current.batteryLevel
        let value = policy.plan(options: options, path: path, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            lowBattery: battery >= 0 && battery < 0.2 && UIDevice.current.batteryState != .charging && UIDevice.current.batteryState != .full,
            now: now, readyPrefix: readyCachedPrefix?() ?? 0)
        let changed = !value.sameWork(as: plan); plan = value
        if changed || force {
            PlaybackDiagnostics.event("cache-policy policy=\(value.mode.rawValue) bytes=\(value.byteLimit) seconds=\(value.targetSeconds ?? 0)")
            onPlan?(value)
        }
        deadline?.cancel(); deadline = nil
        var next = value.nextEvaluation
        if options.predictions, !unsupported, task == nil, retryAfter > now { next = min(next ?? retryAfter, retryAfter) }
        if started, executable, let next {
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow))) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.subscriptionChanged(); self.refresh()
            }
        }
    }
    static func systemPredictions(_ receive: @escaping PredictionConsumer) async throws {
        #if canImport(WirelessInsights) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
        if #available(iOS 26, *) {
            let provider = ServicePredictionProvider()
            do {
                for try await values in provider.servicePredictions {
                    try Task.checkCancellation()
                    func level(_ value: ServicePrediction.Confidence) -> NetworkPrediction.Level {
                        switch value { case .high: .high; case .medium: .medium; case .low: .low; @unknown default: .low }
                    }
                    receive(values.prefix(32).map { value in
                        let impact: NetworkPrediction.Level
                        switch value.impact { case .high: impact = .high; case .medium: impact = .medium; case .low: impact = .low; @unknown default: impact = .low }
                        return NetworkPrediction(start: value.predictedStartTime, duration: value.predictedInterval,
                            impact: impact, confidence: level(value.confidenceScore.prediction),
                            timingConfidence: level(value.confidenceScore.startTime), durationConfidence: level(value.confidenceScore.duration))
                    })
                }
            } catch ServicePredictionError.unsupportedDevice { throw PredictionSourceError.unsupported }
            return
        }
        #endif
        throw PredictionSourceError.unsupported
    }
}
