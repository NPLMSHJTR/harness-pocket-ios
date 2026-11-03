import Foundation
import SwiftUI

// 应用状态。挂在 @MainActor 上：所有 @Published 只在主线程改，
// 网络回调由 DshMux 统一跳回主线程，避免加锁。
@MainActor
final class AppState: ObservableObject {
    @Published private(set) var hosts: [HostConfig] = []
    @Published private(set) var current: HostConfig?
    @Published private(set) var phase: ConnectionPhase = .idle
    @Published private(set) var sessions: [SessionSummary] = []
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var streaming = ""
    @Published private(set) var toolLine: String?
    @Published private(set) var busy = false
    @Published var errorText: String?

    private var client: DshClient?
    private var streamId: String?
    @Published private(set) var activeSessionId: String?
    private let defaults = UserDefaults.standard
    private let hostsKey = "hosts.v1"

    init() {
        loadHosts()
    }

    // MARK: - 主机

    private func loadHosts() {
        guard let data = defaults.data(forKey: hostsKey),
              let decoded = try? JSONDecoder().decode([HostConfig].self, from: data) else { return }
        hosts = decoded
    }

    private func persistHosts() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: hostsKey)
    }

    func addHost(name: String, baseURL: String, token: String) async {
        guard let url = URL(string: baseURL), url.scheme != nil, url.host != nil else {
            errorText = DshError.badURL.errorDescription
            return
        }
        let host = HostConfig(name: name.isEmpty ? (url.host ?? "主机") : name,
                              baseURL: baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL)
        if !hosts.contains(where: { $0.baseURL == host.baseURL }) {
            hosts.append(host)
            persistHosts()
        }
        if !token.isEmpty {
            Keychain.set(token, account: "token:\(host.authority)")
        }
        await connect(host)
    }

    func removeHost(_ host: HostConfig) {
        hosts.removeAll { $0.id == host.id }
        persistHosts()
        Keychain.delete(account: "cookie:\(host.authority)")
        Keychain.delete(account: "token:\(host.authority)")
        if current?.id == host.id { disconnect() }
    }

    // MARK: - 连接

    func connect(_ host: HostConfig) async {
        guard let url = host.url else {
            phase = .failed("地址不合法")
            return
        }
        disconnect()
        current = host
        phase = .connecting
        errorText = nil

        let connection = DshConnection(base: url)
        let client = DshClient(connection: connection)
        self.client = client

        do {
            if let saved = Keychain.get(account: "cookie:\(host.authority)") {
                connection.adopt(cookie: saved)
            }
            var healthy = await connection.checkHealth()

            if !healthy, let token = Keychain.get(account: "token:\(host.authority)") {
                // cookie 过期或端口变了：用启动 token 重新换一次。
                _ = try await connection.login(token: token)
                if let fresh = connection.cookie {
                    Keychain.set(fresh, account: "cookie:\(host.authority)")
                }
                healthy = await connection.checkHealth()
            }
            guard healthy else {
                phase = .failed("主机没有响应，或 cookie 已失效且没有可用的启动 token")
                return
            }

            let mux = try await client.connectMux()
            mux.onDisconnect = { [weak self] reason in
                self?.phase = .failed(reason)
            }
            phase = .ready
            await refreshSessions()
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func showHosts() {
        disconnect()
        current = nil
    }

    func disconnect() {
        if let streamId { client?.unwatch(streamId) }
        streamId = nil
        client?.mux?.close()
        client = nil
        activeSessionId = nil
        phase = .idle
        sessions = []
        messages = []
        streaming = ""
        toolLine = nil
        busy = false
    }

    // MARK: - 会话

    func refreshSessions() async {
        guard let client else { return }
        do {
            sessions = try await client.listSessions()
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func newSession() async {
        guard let client else { return }
        do {
            let id = try await client.createSession()
            await refreshSessions()
            open(sessionId: id, title: "新对话")
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func open(_ session: SessionSummary) {
        open(sessionId: session.id, title: session.title)
    }

    private func open(sessionId: String, title: String) {
        guard let client else { return }
        if let streamId { client.unwatch(streamId) }
        activeSessionId = sessionId
        messages = []
        streaming = ""
        toolLine = nil

        do {
            streamId = try client.watch(sessionId: sessionId) { [weak self] value in
                self?.apply(value)
            }
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func closeSession() {
        if let streamId { client?.unwatch(streamId) }
        streamId = nil
        activeSessionId = nil
        messages = []
        streaming = ""
        toolLine = nil
    }

    // MARK: - 回合

    func send(_ text: String) {
        guard let client, let sessionId = activeSessionId, !text.trimmed.isEmpty else { return }
        busy = true
        streaming = ""
        Task {
            do {
                try await client.prompt(sessionId: sessionId, text: text)
            } catch {
                busy = false
                errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func stop() {
        guard let client, let sessionId = activeSessionId else { return }
        Task { try? await client.cancel(sessionId: sessionId) }
    }

    // MARK: - 事件折叠

    private func apply(_ value: Any) {
        guard let frame = value as? [String: Any], let type = frame["type"] as? String else { return }
        switch type {
        case "session-snapshot":
            let items = frame["messages"] as? [[String: Any]] ?? []
            messages = items.compactMap { item in
                guard let id = item["id"] as? String, let role = item["role"] as? String else { return nil }
                return ChatMessage(id: id, role: role, text: item["text"] as? String ?? "")
            }
            streaming = ""
            busy = false

        case "session-event":
            guard let event = frame["event"] as? [String: Any],
                  let kind = event["type"] as? String else { return }
            if kind == "message", let role = event["role"] as? String, role == "user" {
                messages.append(ChatMessage(id: UUID().uuidString, role: "user", text: event["text"] as? String ?? ""))
                busy = true
                streaming = ""
            } else if kind == "tool-call" {
                let name = event["name"] as? String ?? "tool"
                let status = event["status"] as? String ?? ""
                let summary = event["summary"] as? String ?? ""
                toolLine = status == "ok" ? "\(name) · \(summary)" : "\(name) 运行中…"
            }

        case "assistant":
            streaming += frame["delta"] as? String ?? ""

        case "turn-end":
            if !streaming.isEmpty {
                messages.append(ChatMessage(id: UUID().uuidString, role: "assistant", text: streaming))
            }
            streaming = ""
            busy = false
            Task { await refreshSessions() }

        default:
            break
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
