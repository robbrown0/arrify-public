import Foundation

/// Do not interpolate NSError descriptions, URLs, userInfo, or arbitrary domains.
public enum DiagnosticError {
    public static func fields(_ error: Error?) -> String {
        guard let error else { return "domain=unknown code=0" }
        let detail = error as NSError
        let domains: Set<String> = [NSURLErrorDomain, NSCocoaErrorDomain, "AVFoundationErrorDomain", "NSOSStatusErrorDomain"]
        func domain(_ value: String) -> String { domains.contains(value) ? value : "unknown" }
        var result = "domain=\(domain(detail.domain)) code=\(detail.code)"
        if let underlying = detail.userInfo[NSUnderlyingErrorKey] as? NSError {
            result += " underlying-domain=\(domain(underlying.domain)) underlying-code=\(underlying.code)"
        }
        return result
    }
}
