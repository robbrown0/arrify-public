import Foundation

public enum RequestMultipathPolicy: String, Sendable { case none, handover, interactive }

public enum MultipathPolicy {
    /// The selected origin must already be configured and verified by the
    /// router. Public/home labels choose an address, not playback capabilities.
    /// This hint neither selects an origin nor relaxes cellular-data preferences.
    public static func eligible(_ url: URL, publicAddress: String?, homeAddress: String?) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 443) else { return false }
        return [publicAddress, homeAddress].compactMap { $0 }.contains { address in
            guard let origin = try? Endpoint(address).url,
                  (1...65535).contains(origin.port ?? 443) else { return false }
            return origin.host?.lowercased() == host && (origin.port ?? 443) == (url.port ?? 443)
        }
    }
    public static func command(path: String, method: String) -> RequestMultipathPolicy {
        method == "POST" && ["/api/v1/native/playback", "/api/v1/audiobooks/play"].contains(path) ? .interactive : .none
    }
}
