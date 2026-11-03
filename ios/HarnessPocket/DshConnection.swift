import Foundation

// 传输层：对应 dsh-Go 的 DshConnection。
// 三件事必须严格照做，否则真机会连不上：
//   1. 只接受 GET /?token=… 换 cookie，且必须拦下 303 自己去读 Set-Cookie；
//   2. 之后每个请求都带这条 cookie，并且永远不发 Origin；
//   3. cookie 与 host:port 绑定，换端口就重新登录。
final class DshConnection {
    let base: URL
    private let session: URLSession
    private let redirectBlocker: RedirectBlocker
    private(set) var cookie: String?

    init(base: URL) {
        self.base = base
        let blocker = RedirectBlocker()
        self.redirectBlocker = blocker
        var config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false      // 自己管 cookie，避免和 CookieStorage 打架
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: blocker, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// 复用 Keychain 里已有的 cookie（同一 host:port 才能复用）。
    func adopt(cookie: String) {
        self.cookie = cookie
    }

    /// 用启动 token 换会话 cookie，返回 "name=value"。
    func login(token: String) async throws -> String {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw DshError.badURL
        }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { throw DshError.badURL }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DshError.protocolError("no HTTP response")
        }
        if http.statusCode == 401 {
            throw DshError.unauthorized
        }
        guard http.statusCode == 303 || http.statusCode == 302 else {
            throw DshError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let raw = Self.header("Set-Cookie", in: http),
              let pair = Self.cookiePair(from: raw),
              pair.hasPrefix("dsh-auth-") else {
            throw DshError.protocolError("login redirect carried no dsh-auth cookie")
        }
        cookie = pair
        return pair
    }

    /// 健康检查：带 cookie 请求 GET /，200 说明主机可用。
    func checkHealth() async -> Bool {
        var request = URLRequest(url: base)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// 一元调用，信封与 dsh-Go 的 DshHttpCarrier 一致。
    func call(_ endpoint: String, args: [String: Any]) async throws -> Any? {
        guard let url = URL(string: "/api/\(endpoint)", relativeTo: base) else {
            throw DshError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let rpcId = UUID().uuidString
        let envelope: [String: Any] = [
            "type": "client-request",
            "rpcId": rpcId,
            "method": endpoint,
            "payload": ["args": args],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: envelope)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DshError.protocolError("no HTTP response")
        }
        if http.statusCode == 401 { throw DshError.unauthorized }
        if http.statusCode == 403 { throw DshError.refused("Host/Origin 信任围栏拒绝了请求") }
        guard http.statusCode == 200 else {
            throw DshError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              decoded["type"] as? String == "server-response" else {
            throw DshError.protocolError("invalid server-response envelope")
        }
        if let echoed = decoded["rpcId"] as? String, echoed != rpcId {
            throw DshError.protocolError("rpcId mismatch")
        }
        guard let result = decoded["result"] as? [String: Any] else {
            throw DshError.protocolError("server-response without result")
        }
        if result["ok"] as? Bool == true {
            return result["value"]
        }
        let error = result["error"] as? [String: Any]
        let code = error?["code"] as? String ?? "unknown"
        let message = error?["message"] as? String ?? ""
        throw DshError.refused(message.isEmpty ? code : "\(code)：\(message)")
    }

    // MARK: - helpers

    private static func header(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, key.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
        }
        return nil
    }

    private static func cookiePair(from setCookie: String) -> String? {
        let first = setCookie.split(separator: ";").first.map(String.init) ?? setCookie
        return first.contains("=") ? first.trimmingCharacters(in: .whitespaces) : nil
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // 不跟随：303 上的 Set-Cookie 才是我们要的东西。
        completionHandler(nil)
    }
}
