import Foundation
import Network

enum CompanionWire {
    static let serviceType = "_ucguard._tcp"
    static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        // Use the local network; do not add another AWDL peer-to-peer session.
        p.includePeerToPeer = false
        return p
    }
    static func send(_ message: CompanionMessage, pair: CompanionPair, on connection: NWConnection,
                     completion: @escaping (Error?) -> Void) {
        do {
            let bytes = try CompanionCodec.seal(message, pair: pair)
            let n = UInt32(bytes.count)
            var frame = Data([UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
            frame.append(bytes)
            connection.send(content: frame, completion: .contentProcessed { completion($0) })
        } catch { completion(error) }
    }
    private static func read(_ count: Int, on connection: NWConnection, accumulated: Data = Data(),
                             completion: @escaping (Result<Data, Error>) -> Void) {
        let remaining = count - accumulated.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
            if let error { completion(.failure(error)); return }
            var value = accumulated; if let data { value.append(data) }
            if value.count == count { completion(.success(value)); return }
            guard !complete, data?.isEmpty == false else { completion(.failure(UCError.message("配套连接已结束。"))); return }
            read(count, on: connection, accumulated: value, completion: completion)
        }
    }
    static func receive(pair: CompanionPair, on connection: NWConnection,
                        completion: @escaping (Result<CompanionMessage, Error>) -> Void) {
        read(4, on: connection) { header in
            do {
                let size = try header.get().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard size >= 28, size <= CompanionCodec.limit else { throw UCError.message("配套消息长度无效。") }
                read(Int(size), on: connection) { body in
                    completion(Result { try CompanionCodec.open(body.get(), pair: pair) })
                }
            } catch { completion(.failure(error)) }
        }
    }
}

/// One bounded attempt per manual click. All networking callbacks share this queue.
final class CompanionClient {
    private let pair: CompanionPair
    private let queue = DispatchQueue(label: "UCGuard.CompanionClient")
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var deadline: DispatchWorkItem?
    private var cancelledTimer: DispatchSourceTimer?
    private var finished = false
    private var accepted = false
    private var completion: ((CompanionOutcome) -> Void)?
    private let kind: String
    private let incident: UUID?
    private let requestedEnd: Date?
    private let targetHost: Bool
    init(pair: CompanionPair, kind: String = "recover", incident: UUID? = nil, requestedEnd: Date? = nil, targetHost: Bool = false) {
        self.pair = pair; self.kind = kind; self.incident = incident; self.requestedEnd = requestedEnd
        self.targetHost = targetHost
    }
    func cancel() { queue.async { self.finish(.localOnly("配套请求已取消。")) } }
    func recoverBlocking(cancelled: @escaping () -> Bool) -> CompanionOutcome {
        let done = DispatchSemaphore(value: 0)
        let box = CompanionOutcomeBox()
        recover(cancelled: cancelled) { outcome in box.set(outcome); done.signal() }
        if done.wait(timeout: .now() + 60) != .success {
            queue.async { self.finish(.localOnly("配套请求超时，使用本机恢复。")) }
            return .localOnly("配套请求超时，使用本机恢复。")
        }
        return box.get() ?? .localOnly("配套助手未响应，使用本机恢复。")
    }
    func recover(cancelled: @escaping () -> Bool, endpoint: NWEndpoint? = nil,
                 completion: @escaping (CompanionOutcome) -> Void) {
        queue.async {
            self.completion = completion
            self.arm(seconds: 8)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 0.2)
            timer.setEventHandler { if cancelled() { self.finish(.localOnly("电脑已睡眠，配套请求已取消。")) } }
            self.cancelledTimer = timer; timer.resume()
            if let endpoint { self.connect(endpoint); return }
            let browser = NWBrowser(for: .bonjour(type: CompanionWire.serviceType, domain: nil), using: CompanionWire.parameters())
            self.browser = browser
            browser.stateUpdateHandler = { state in
                if case .failed = state { self.finish(.localOnly("配套助手不可达，使用本机恢复。")) }
            }
            browser.browseResultsChangedHandler = { results, _ in
                guard self.connection == nil, !self.finished else { return }
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint, name == (self.targetHost ? self.pair.hostServiceName : self.pair.serviceName) {
                        self.connect(result.endpoint); break
                    }
                }
            }
            browser.start(queue: self.queue)
        }
    }
    private func arm(seconds: Double) {
        deadline?.cancel()
        let item = DispatchWorkItem { self.finish(.localOnly(self.accepted
            ? "配套端已接收，但恢复结果超时。" : "配套助手未响应，使用本机恢复。")) }
        deadline = item; queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func connect(_ endpoint: NWEndpoint) {
        guard !finished, connection == nil else { return }
        browser?.cancel(); browser = nil
        let connection = NWConnection(to: endpoint, using: CompanionWire.parameters())
        self.connection = connection
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if self.kind != "recover" { self.arm(seconds: 8) }
                self.challenge(on: connection)
            case .failed: self.finish(.localOnly("配套助手连接失败，使用本机恢复。"))
            default: break
            }
        }
        connection.start(queue: queue)
    }
    private func challenge(on connection: NWConnection) {
        CompanionWire.receive(pair: pair, on: connection) { result in
            guard !self.finished else { return }
            do {
                let challenge = try result.get()
                guard challenge.kind == "challenge" else { throw UCError.message("配套身份验证失败。") }
                if self.kind != "recover", !challenge.detail.split(separator: ",").contains(Substring(self.kind)) {
                    self.finish(.unsupported); return
                }
                CompanionWire.send(CompanionMessage(id: challenge.id, kind: self.kind, incident: self.incident, requestedEnd: self.requestedEnd), pair: self.pair, on: connection) { error in
                    if error != nil { self.finish(.localOnly("配套请求失败，使用本机恢复。")); return }
                    self.response(id: challenge.id, on: connection)
                }
            } catch { self.finish(.localOnly("配套身份验证失败，使用本机恢复。")) }
        }
    }
    private func response(id: UUID, on connection: NWConnection) {
        CompanionWire.receive(pair: pair, on: connection) { result in
            guard !self.finished else { return }
            do {
                let message = try result.get()
                guard message.id == id else { throw UCError.message("配套响应不匹配。") }
                switch message.kind {
                case let responseKind where ["status", "diagnose", "requestRecovery"].contains(responseKind) && self.kind != "recover":
                    guard message.kind == self.kind, message.incident == self.incident, message.payload != nil else { throw UCError.message("配套诊断响应不匹配。") }
                    self.finish(.observed(message))
                case "accepted" where !self.accepted:
                    self.accepted = true; self.arm(seconds: 50); self.response(id: id, on: connection)
                case "done" where self.accepted:
                    self.finish(.recovered(message.name.isEmpty ? "Air" : message.name))
                case "failed":
                    self.finish(.localOnly("配套端：" + message.detail))
                default: throw UCError.message("配套响应无效。")
                }
            } catch { self.finish(.localOnly("未收到配套恢复结果，使用本机恢复。")) }
        }
    }
    private func finish(_ outcome: CompanionOutcome) {
        guard !finished else { return }; finished = true
        deadline?.cancel(); deadline = nil; cancelledTimer?.cancel(); cancelledTimer = nil
        browser?.cancel(); browser = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        let callback = completion; completion = nil; callback?(outcome)
    }
}

private final class CompanionOutcomeBox {
    private let lock = NSLock()
    private var value: CompanionOutcome?
    func set(_ value: CompanionOutcome) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> CompanionOutcome? { lock.lock(); defer { lock.unlock() }; return value }
}

final class CompanionServer {
    typealias Recover = (CompanionMessage, @escaping () -> Bool, @escaping (Result<Void, Error>) -> Void) -> Void
    typealias Inspect = (CompanionMessage, @escaping (Result<Data, Error>) -> Void) -> Void
    private let pair: CompanionPair
    private let queue = DispatchQueue(label: "UCGuard.CompanionServer")
    private var listener: NWListener?
    private var sessions: [UUID: CompanionSession] = [:]
    private let recover: Recover
    private let status: (String) -> Void
    private let inspect: Inspect?
    private let capabilities: String
    init(pair: CompanionPair, recover: @escaping Recover, inspect: Inspect? = nil, capabilities: String = "status,diagnose", status: @escaping (String) -> Void) {
        self.pair = pair; self.recover = recover; self.status = status; self.inspect = inspect
        self.capabilities = capabilities
    }
    var port: NWEndpoint.Port? { listener?.port }
    func start(port: NWEndpoint.Port = .any, advertise: Bool = true, serviceName: String? = nil) throws {
        let listener = try NWListener(using: CompanionWire.parameters(), on: port)
        self.listener = listener
        if advertise { listener.service = NWListener.Service(name: serviceName ?? pair.serviceName, type: CompanionWire.serviceType) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: self.status("已待命，配合 \(self.pair.hostName)")
            case .failed, .waiting: self.status("局域网暂时不可用，请检查网络权限")
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            guard self.sessions.count < 4 else { connection.cancel(); return }
            let id = UUID()
            let session = CompanionSession(connection: connection, pair: self.pair, queue: self.queue, recover: self.recover, inspect: self.inspect, capabilities: self.capabilities) {
                self.sessions[id] = nil
            }
            self.sessions[id] = session; session.start()
        }
        listener.start(queue: queue)
    }
    func stop() {
        queue.async {
            self.listener?.stateUpdateHandler = nil; self.listener?.newConnectionHandler = nil
            self.listener?.cancel(); self.listener = nil
            let sessions = Array(self.sessions.values); sessions.forEach { $0.close() }
        }
    }
}

private final class CompanionSession {
    private let connection: NWConnection
    private let pair: CompanionPair
    private let queue: DispatchQueue
    private let recover: CompanionServer.Recover
    private let inspect: CompanionServer.Inspect?
    private let capabilities: String
    private let closed: () -> Void
    private let challenge = UUID()
    private let created = Date()
    private let lifetime = CompanionRequestLifetime()
    private var timeout: DispatchWorkItem?
    private var finished = false
    init(connection: NWConnection, pair: CompanionPair, queue: DispatchQueue,
         recover: @escaping CompanionServer.Recover, inspect: CompanionServer.Inspect?, capabilities: String, closed: @escaping () -> Void) {
        self.connection = connection; self.pair = pair; self.queue = queue; self.recover = recover; self.closed = closed
        self.inspect = inspect
        self.capabilities = capabilities
    }
    func start() {
        arm(8)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                CompanionWire.send(CompanionMessage(id: self.challenge, kind: "challenge", detail: self.inspect == nil ? "" : self.capabilities), pair: self.pair, on: self.connection) { error in
                    guard error == nil else { self.close(); return }
                    self.receiveRequest()
                }
            case .failed, .cancelled: self.close()
            default: break
            }

        }
        connection.start(queue: queue)
    }
    private func arm(_ seconds: Double) {
        timeout?.cancel()
        let item = DispatchWorkItem { self.close() }; timeout = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func receiveRequest() {
        CompanionWire.receive(pair: pair, on: connection) { result in
            guard !self.finished, Date().timeIntervalSince(self.created) <= 8,
                  let message = try? result.get(), CompanionCodec.accepts(message, challenge: self.challenge) else {
                self.close(); return
            }
            if message.kind != "recover" {
                guard self.capabilities.split(separator: ",").contains(Substring(message.kind)), let inspect = self.inspect else { self.close(); return }
                self.arm(8)
                inspect(message) { result in
                    self.queue.async {
                        guard !self.finished else { return }
                        let response: CompanionMessage
                        switch result {
                        case .success(let payload):
                            response = CompanionMessage(id: self.challenge, kind: message.kind, payload: payload, incident: message.incident)
                        case .failure(let error):
                            response = CompanionMessage(id: self.challenge, kind: "failed", detail: String(error.localizedDescription.prefix(500)))
                        }
                        CompanionWire.send(response, pair: self.pair, on: self.connection) { _ in self.close() }
                    }
                }
                return
            }
            // Exactly one authenticated request is accepted per fresh challenge/connection.
            self.arm(50)
            CompanionWire.send(CompanionMessage(id: self.challenge, kind: "accepted"), pair: self.pair, on: self.connection) { error in
                guard error == nil, !self.finished else { self.close(); return }
                // Keep a receive pending to detect EOF, revocation, or a second request.
                self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in self.close() }
                self.recover(message, self.lifetime.isCancelled) { result in
                    self.queue.async {
                        guard !self.finished else { return }
                        let kind: String, detail: String
                        switch result {
                        case .success: kind = "done"; detail = "服务已恢复，请验证穿屏。"
                        case .failure(let error): kind = "failed"; detail = String(error.localizedDescription.prefix(500))
                        }
                        let reply = CompanionMessage(id: self.challenge, kind: kind,
                            name: Host.current().localizedName ?? "Air", detail: detail)
                        CompanionWire.send(reply, pair: self.pair, on: self.connection) { _ in self.close() }
                    }
                }
            }
        }
    }
    func close() {
        guard !finished else { return }; finished = true
        lifetime.cancel()
        timeout?.cancel(); timeout = nil; connection.stateUpdateHandler = nil; connection.cancel(); closed()
    }
}

private final class CompanionRequestLifetime {
    private let lock = NSLock()
    private var cancelled = false
    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
