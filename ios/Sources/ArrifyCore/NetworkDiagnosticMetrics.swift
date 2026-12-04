import Foundation

#if !canImport(FoundationNetworking)
/// Transaction timings include waiting on the network/server, not just transfer.
/// Request/response headers, addresses, URLs and names never enter this summary.
public enum NetworkDiagnosticMetrics {
    public static func events(task: URLSessionTask, metrics: URLSessionTaskMetrics, source: String) -> [String] {
        guard ["api", "artwork", "cache"].contains(source) else { return [] }
        // Keep healthy frequent polling quiet; capture slow operations and errors.
        guard metrics.taskInterval.duration >= 1 || task.error != nil ||
                ((task.response as? HTTPURLResponse)?.statusCode ?? 0) >= 400 else { return [] }
        return metrics.transactionMetrics.prefix(8).map { value in
            func ms(_ start: Date?, _ end: Date?) -> Int {
                guard let start, let end else { return 0 }
                return Int(min(86_400_000, max(0, end.timeIntervalSince(start) * 1000)))
            }
            return "network-metrics source=\(source) request=\(task.taskIdentifier) ms=\(ms(metrics.taskInterval.start, metrics.taskInterval.end)) dns-ms=\(ms(value.domainLookupStartDate, value.domainLookupEndDate)) connect-ms=\(ms(value.connectStartDate, value.connectEndDate)) tls-ms=\(ms(value.secureConnectionStartDate, value.secureConnectionEndDate)) response-ms=\(ms(value.requestEndDate, value.responseStartDate)) transfer-ms=\(ms(value.responseStartDate, value.responseEndDate)) transferred=\(value.countOfResponseBodyBytesReceived) reused=\(value.isReusedConnection)"
        }
    }
}
#endif
