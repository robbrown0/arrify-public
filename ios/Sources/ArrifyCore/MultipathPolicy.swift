import Foundation

public enum RequestMultipathPolicy: String, Sendable { case none, handover, interactive }

public enum MultipathPolicy {
    /// Only the already selected, configured public HTTPS origin is eligible.
    /// This is not route selection. Proofs, remote grants and authentication keep
    /// their existing transports and cannot gain access to a private origin here.
    public static func eligible(_ url: URL, publicAddress: String?, homeAddress: String?) -> Bool {
        guard let publicAddress, let origin = URL(string: publicAddress), url.scheme == "https",
              url.host?.lowercased() == origin.host?.lowercased(), (url.port ?? 443) == (origin.port ?? 443),
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix(".local"),
              !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"), !host.hasSuffix(".lan"),
              !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        if let homeAddress, let home = URL(string: homeAddress), home.host?.lowercased() == url.host?.lowercased(),
           (home.port ?? 443) == (url.port ?? 443) { return false }
        return true
    }
    public static func command(path: String, method: String) -> RequestMultipathPolicy {
        method == "POST" && ["/api/v1/native/playback", "/api/v1/audiobooks/play"].contains(path) ? .interactive : .none
    }
}
