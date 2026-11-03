import Foundation

// 业务层：对应 dsh-Go 的 DshClient。只实现竖切所需的最小端点集，
// 其余端点按同样形状追加即可（session/rename、session/fork、session/search…）。
final class DshClient {
    let connection: DshConnection
    private(set) var mux: DshMux?

    init(connection: DshConnection) {
        self.connection = connection
    }

    // MARK: - 建链

    func connectMux() async throws -> DshMux {
        mux?.close()
        guard let cookie = connection.cookie else { throw DshError.unauthorized }
        let mux = DshMux(base: connection.base, cookie: cookie)
        try await mux.connect()
        self.mux = mux
        return mux
    }

    // MARK: - 会话

    func listSessions() async throws -> [SessionSummary] {
        let value = try await connection.call("session/list", args: ["_request": [String: Any]()])
        guard let dict = value as? [String: Any],
              let items = dict["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return SessionSummary(
                id: id,
                title: item["title"] as? String ?? "未命名对话",
                updatedAt: Self.date(item["updatedAt"]),
                messageCount: item["messageCount"] as? Int ?? 0
            )
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    func createSession() async throws -> String {
        let value = try await connection.call("session/create", args: ["request": [String: Any]()])
        guard let dict = value as? [String: Any], let id = dict["sessionId"] as? String else {
            throw DshError.protocolError("session/create 没有返回 sessionId")
        }
        return id
    }

    func prompt(sessionId: String, text: String) async throws {
        let request: [String: Any] = [
            "requestId": UUID().uuidString,
            "sessionId": sessionId,
            "mode": "queue",
            "content": [["type": "text", "text": text]],
        ]
        _ = try await connection.call("session/prompt", args: ["request": request])
    }

    func cancel(sessionId: String) async throws {
        _ = try await connection.call("session/cancel", args: ["request": ["sessionId": sessionId]])
    }

    // MARK: - 跟随一条会话

    /// 打开 session/follow。首帧按约定必须是 snapshot，之后是增量。
    /// 返回 streamId，结束时调用 mux.cancel(streamId:)。
    func watch(sessionId: String, onValue: @escaping (Any) -> Void) throws -> String {
        guard let mux else { throw DshError.protocolError("mux 未连接") }
        let streamId = "follow-\(sessionId)-\(UUID().uuidString.prefix(8))"
        let args: [String: Any] = [
            "request": [
                "address": ["kind": "session", "sessionId": sessionId],
                "assistantStream": true,
            ],
        ]
        mux.open(streamId: streamId, endpoint: "session/follow", args: args, handler: onValue)
        return streamId
    }

    func unwatch(_ streamId: String) {
        mux?.cancel(streamId: streamId)
    }

    // MARK: - helpers

    private static func date(_ raw: Any?) -> Date {
        if let number = raw as? Double {
            // DSH 的时间戳是毫秒；为兼容秒级实现做一次量级判断。
            return Date(timeIntervalSince1970: number > 1_000_000_000_000 ? number / 1000 : number)
        }
        if let number = raw as? Int {
            let value = Double(number)
            return Date(timeIntervalSince1970: value > 1_000_000_000_000 ? value / 1000 : value)
        }
        if let text = raw as? String {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: text) { return date }
        }
        return Date(timeIntervalSince1970: 0)
    }
}
