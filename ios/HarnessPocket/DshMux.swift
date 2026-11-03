import Foundation

// 多路复用：对应 dsh-Go 的 DshMux。
// 语义只保留三条关键规则：
//   · 每条连接的第一条流必须是 $events，它的首个 item 必须是 ready；
//   · 一次 ready 定义一个"代际"，断线后所有流都要在新代际里重开；
//   · 断线不重放数据，重连后靠 follow 的新快照对齐。
// 状态只在主线程读写，WebSocket 回调统一跳回主线程。
final class DshMux {
    private let base: URL
    private let cookie: String
    private let session: URLSession
    private var task: URLSessionWebSocketTask?

    private var handlers: [String: (Any) -> Void] = [:]
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var readyTimer: DispatchWorkItem?

    private(set) var generation = 0
    private(set) var clientId: String?
    var onDisconnect: ((String) -> Void)?
    var onUnknownFrame: ((String, Any) -> Void)?

    init(base: URL, cookie: String) {
        self.base = base
        self.cookie = cookie
        self.session = URLSession(configuration: .default)
    }

    /// 建链路并等到 $events 的 ready。失败会 throw，调用方据此提示重试。
    func connect(timeout: TimeInterval = 12) async throws {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw DshError.badURL
        }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/api/remote.mux"
        comps.query = nil
        guard let url = comps.url else { throw DshError.badURL }

        var request = URLRequest(url: url)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")

        let socket = session.webSocketTask(with: request)
        task = socket
        socket.resume()
        receiveLoop()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyWaiter = continuation
            let work = DispatchWorkItem { [weak self] in
                self?.finishReady(.failure(DshError.protocolError("$events 未在 \(Int(timeout))s 内给出 ready")))
            }
            readyTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
            open(streamId: "$events", endpoint: "$events", args: [:]) { [weak self] value in
                guard let self else { return }
                guard let dict = value as? [String: Any],
                      let type = dict["type"] as? String else { return }
                if type == "ready" {
                    self.generation += 1
                    self.clientId = dict["clientId"] as? String
                    self.finishReady(.success(()))
                }
            }
        }
    }

    private func finishReady(_ result: Result<Void, Error>) {
        readyTimer?.cancel()
        readyTimer = nil
        guard let waiter = readyWaiter else { return }
        readyWaiter = nil
        switch result {
        case .success: waiter.resume()
        case .failure(let error): waiter.resume(throwing: error)
        }
    }

    private func receiveLoop() {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                let reason = (error as NSError).localizedDescription
                DispatchQueue.main.async { self.onDisconnect?(reason) }
            case .success(let message):
                if case .string(let text) = message {
                    DispatchQueue.main.async { self.handle(text) }
                }
                self.receiveLoop()
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }

        switch type {
        case "item":
            guard let streamId = object["streamId"] as? String, let value = object["value"] else { return }
            if let handler = handlers[streamId] {
                handler(value)
            } else {
                onUnknownFrame?(streamId, value)
            }
        case "end":
            if let streamId = object["streamId"] as? String { handlers[streamId] = nil }
        case "error":
            if let streamId = object["streamId"] as? String,
               let error = object["error"] as? [String: Any] {
                let message = error["message"] as? String ?? "stream error"
                if streamId == "$events" {
                    finishReady(.failure(DshError.protocolError(message)))
                } else {
                    onDisconnect?(message)
                }
            }
        default:
            break
        }
    }

    /// 打开一条逻辑流。streamId 由调用方保证唯一（同一代际内）。
    func open(streamId: String, endpoint: String, args: [String: Any], handler: ((Any) -> Void)? = nil) {
        if let handler { handlers[streamId] = handler }
        send([
            "type": "open",
            "streamId": streamId,
            "endpoint": endpoint,
            "payload": ["args": args],
        ])
    }

    func cancel(streamId: String) {
        handlers[streamId] = nil
        send(["type": "cancel", "streamId": streamId])
    }

    private func send(_ frame: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    func close() {
        handlers.removeAll()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }
}
