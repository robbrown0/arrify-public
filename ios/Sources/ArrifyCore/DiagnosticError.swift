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
        if let error = error as? APIError {
            switch error {
            case .retryDeferred: result += " reason=cooldown"
            case .signInRequired: result += " reason=authentication"
            case .serverChanged: result += " reason=identity"
            case .rejected(let status, _, _):
                if (100...599).contains(status) { result += " reason=http-\(status)" }
            default: break
            }
        }
        return result
    }
}
