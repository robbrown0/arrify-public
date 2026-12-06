import Foundation

/// The NowPlaying extension replies over a system XPC boundary. Never forward
/// arbitrary Swift errors, underlying errors or framework userInfo objects.
/// Internal recovery must classify the original error before calling this.
public enum RemoteControlBoundaryError {
    public static func sanitized(_ error: any Error) -> NSError {
        let original = error as NSError
        let allowed: Set<Int> = [NSURLErrorCancelled, NSURLErrorTimedOut,
            NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost, NSURLErrorBadServerResponse,
            NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication]
        let code: Int
        if RequestCancellation.matches(error) { code = NSURLErrorCancelled }
        else if original.domain == NSURLErrorDomain, allowed.contains(original.code) { code = original.code }
        else { code = NSURLErrorUnknown }
        return NSError(domain: NSURLErrorDomain, code: code, userInfo: [:])
    }
}
