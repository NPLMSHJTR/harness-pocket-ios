import Foundation

// 主机配置。baseURL 形如 http://192.168.1.20:3080 或 http://127.0.0.1:3080（SSH 转发）。
struct HostConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var baseURL: String

    var url: URL? { URL(string: baseURL) }

    // cookie 的键包含 authority：DSH 的会话 cookie 与 host:port 绑定，
    // 换端口就失效，所以不能在所有主机之间共用一份。
    var authority: String {
        guard let url else { return baseURL }
        let port = url.port.map(String.init) ?? (url.scheme == "https" ? "443" : "80")
        return "\(url.host ?? ""):\(port)"
    }
}

struct SessionSummary: Identifiable, Hashable {
    let id: String
    var title: String
    var updatedAt: Date
    var messageCount: Int
}

struct ChatMessage: Identifiable, Hashable {
    let id: String
    var role: String      // "user" | "assistant"
    var text: String
    var streaming: Bool = false
}

enum ConnectionPhase: Equatable {
    case idle
    case connecting
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "正在连接"
        case .ready: return "已连接"
        case .failed(let reason): return "连接失败：\(reason)"
        }
    }
}

enum DshError: LocalizedError {
    case badURL
    case unauthorized
    case http(Int, String)
    case protocolError(String)
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "地址不合法，需要 http(s)://主机:端口"
        case .unauthorized: return "登录被拒：token 失效，或 cookie 与当前 host:port 不匹配"
        case .http(let code, let body): return "HTTP \(code)：\(body.prefix(120))"
        case .protocolError(let detail): return "协议错误：\(detail)"
        case .refused(let detail): return "主机拒绝：\(detail)"
        }
    }
}
