import Foundation
import NowPlaying

@available(iOS 27.0, *)
struct RemoteMediaState: RemoteMediaSessionAttributes, Sendable {
    let id: String
    let owner: String
    let epoch: Int
    let trackID: String
    let title: String
    let artist: String
    let album: String
    let destination: String
    let playing: Bool
    let position: Double
    let duration: Double
    let timestamp: Double
    let artwork: String?
}

/// The extension has no playback engine and never activates an audio session.
@available(iOS 27.0, *)
@MainActor final class RemoteMediaClient {
    let id: String
    init(id: String) { self.id=id }
    private func request<T: Decodable>(_ body: [String:String]) async throws -> T {
        let access=try RemoteMediaVault.load(id)
        guard let base=URL(string:access.endpoint), ["https","http"].contains(base.scheme),
              let url=URL(string:"/api/v1/native/remote-media/extension",relativeTo:base)?.absoluteURL,
              url.host==base.host, url.scheme==base.scheme, url.port==base.port else { throw URLError(.badURL) }
        var request=URLRequest(url:url); request.httpMethod="POST"; request.timeoutInterval=8
        request.setValue(access.grant,forHTTPHeaderField:"X-Arrify-Control-Grant")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.httpBody=try JSONSerialization.data(withJSONObject:body)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies=false
        let session=URLSession(configuration:configuration,delegate:NoRemoteRedirects(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (data,response)=try await session.data(for:request)
        guard let response=response as? HTTPURLResponse, response.statusCode==200 else { throw URLError(.userAuthenticationRequired) }
        // Read from the vault again: sign-out/replacement while a request was in flight invalidates its result.
        guard try RemoteMediaVault.load(id).grant==access.grant else { throw CancellationError() }
        return try JSONDecoder().decode(T.self,from:data)
    }
    func read(command: String? = nil, token: String? = nil) async throws -> RemoteMediaState {
        struct Challenge: Decodable { let nonce: String; let service: String }
        let challenge: Challenge=try await request(["action":"challenge","purpose":command ?? "status"])
        let proof=try await LocalPeerVerification.exchange(service:challenge.service,nonce:challenge.nonce)
        var body=["action":command == nil ? "read":"control","nonce":challenge.nonce,"proof":proof]
        if let command { body["command"]=command }
        if let token { body["action"]="register"; body["token"]=token }
        let state: RemoteMediaState=try await request(body)
        guard state.id==id else { throw URLError(.badServerResponse) }
        return state
    }
    func end() async {
        struct Result: Decodable { let ok: Bool }
        let _: Result?=try? await request(["action":"end"])
        RemoteMediaVault.remove(id)
    }
}
private final class NoRemoteRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
