import Foundation
import Network

final class TestCounter {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.lock(); value += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@main enum CompanionChecks {
    static func main() throws {
        let pair = try CompanionPair.create()
        let id = UUID()
        let request = CompanionMessage(id: id, kind: "recover")
        let sealed = try CompanionCodec.seal(request, pair: pair)
        let decoded = try CompanionCodec.open(sealed, pair: pair)
        precondition(decoded.id == id)
        var tampered = sealed; tampered[tampered.count - 1] ^= 1
        precondition((try? CompanionCodec.open(tampered, pair: pair)) == nil, "Tampering must fail authentication")
        let stranger = try CompanionPair.create()
        precondition((try? CompanionCodec.open(sealed, pair: stranger)) == nil, "Unpaired computers cannot decrypt")
        let wrongIdentity = CompanionPair(version: 1, id: UUID(), secret: pair.secret, hostName: "Other")
        precondition((try? CompanionCodec.open(sealed, pair: wrongIdentity)) == nil, "Pair identity is authenticated too")
        precondition(!CompanionCodec.accepts(request, challenge: UUID()), "Old connection requests cannot be replayed")
        precondition(!CompanionCodec.accepts(CompanionMessage(id: id, kind: "shell"), challenge: id), "Only fixed recovery command exists")
        precondition(!CompanionCodec.accepts(CompanionMessage(id: id, kind: "challenge"), challenge: id), "Reflected challenge cannot run recovery")
        precondition((try? CompanionPair(version: 1, id: id, secret: Data([1]), hostName: "Host").validate()) == nil)

        let ready = DispatchSemaphore(value: 0), counter = TestCounter()
        let server = CompanionServer(pair: pair, recover: { _, _, completion in
            counter.add(); completion(.success(())) // Never touches real UC processes.
        }, status: { if $0.hasPrefix("已待命") { ready.signal() } })
        try server.start(advertise: false)
        precondition(ready.wait(timeout: .now() + 5) == .success)
        guard let port = server.port else { fatalError("No listening port") }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        func attempt(_ credentials: CompanionPair) -> CompanionOutcome {
            let done = DispatchSemaphore(value: 0)
            let client = CompanionClient(pair: credentials)
            var output: CompanionOutcome?
            client.recover(cancelled: { false }, endpoint: endpoint) { output = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 10) == .success)
            return output!
        }
        if case .recovered = attempt(pair) {} else { fatalError("Valid pair should coordinate") }
        precondition(counter.get() == 1)
        if case .localOnly = attempt(stranger) {} else { fatalError("Stranger must fall back") }
        precondition(counter.get() == 1, "Failed authentication cannot invoke recovery")
        if case .recovered = attempt(pair) {} else { fatalError("Next click must work without cooldown") }
        precondition(counter.get() == 2)
        let splitDone = DispatchSemaphore(value: 0)
        let splitConnection = NWConnection(to: endpoint, using: CompanionWire.parameters())
        let splitQueue = DispatchQueue(label: "test.fragmented")
        splitConnection.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            CompanionWire.receive(pair: pair, on: splitConnection) { challengeResult in
                let challenge = try! challengeResult.get()
                let bytes = try! CompanionCodec.seal(CompanionMessage(id: challenge.id, kind: "recover"), pair: pair)
                let count = UInt32(bytes.count)
                var frame = Data([UInt8(count >> 24), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)])
                frame.append(bytes)
                func sendPart(_ remaining: Data) {
                    guard !remaining.isEmpty else {
                        CompanionWire.receive(pair: pair, on: splitConnection) { ack in
                            precondition((try! ack.get()).kind == "accepted")
                            CompanionWire.receive(pair: pair, on: splitConnection) { done in
                                precondition((try! done.get()).kind == "done"); splitDone.signal()
                            }
                        }; return
                    }
                    splitConnection.send(content: Data(remaining.prefix(3)), completion: .contentProcessed { error in
                        precondition(error == nil); sendPart(Data(remaining.dropFirst(3)))
                    })
                }
                sendPart(frame)
            }
        }
        splitConnection.start(queue: splitQueue)
        precondition(splitDone.wait(timeout: .now() + 5) == .success)
        splitConnection.cancel()
        precondition(counter.get() == 3, "Fragmented TCP framing must decode exactly one request")
        server.stop()

        let failedReady = DispatchSemaphore(value: 0)
        let failing = CompanionServer(pair: pair, recover: { _, _, completion in completion(.failure(UCError.message("本机通用控制已关闭"))) },
            status: { if $0.hasPrefix("已待命") { failedReady.signal() } })
        try failing.start(advertise: false)
        precondition(failedReady.wait(timeout: .now() + 5) == .success)
        let failedClient = CompanionClient(pair: pair), failedDone = DispatchSemaphore(value: 0)
        failedClient.recover(cancelled: { false }, endpoint: .hostPort(host: "127.0.0.1", port: failing.port!)) {
            guard case .localOnly(let detail) = $0, detail.contains("关闭") else { fatalError("Remote failure should be explained") }
            failedDone.signal()
        }
        precondition(failedDone.wait(timeout: .now() + 10) == .success)
        failing.stop()

        let unavailable = CompanionClient(pair: pair), fallbackDone = DispatchSemaphore(value: 0)
        unavailable.recover(cancelled: { false }, endpoint: endpoint) {
            guard case .localOnly = $0 else { fatalError("Unreachable helper should fall back") }; fallbackDone.signal()
        }
        precondition(fallbackDone.wait(timeout: .now() + 10) == .success)
        let asleep = CompanionClient(pair: pair), asleepDone = DispatchSemaphore(value: 0)
        asleep.recover(cancelled: { true }, endpoint: endpoint) {
            guard case .localOnly = $0 else { fatalError("Sleep cancels helper request") }; asleepDone.signal()
        }
        precondition(asleepDone.wait(timeout: .now() + 3) == .success)
        let revokeReady = DispatchSemaphore(value: 0), invoked = DispatchSemaphore(value: 0), revoked = DispatchSemaphore(value: 0)
        let revoking = CompanionServer(pair: pair, recover: { _, cancelled, _ in
            invoked.signal()
            DispatchQueue.global().async {
                let end = Date().addingTimeInterval(3)
                while !cancelled() && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
                precondition(cancelled(), "Stopping helper must cancel active remote flow"); revoked.signal()
            }
        }, status: { if $0.hasPrefix("已待命") { revokeReady.signal() } })
        try revoking.start(advertise: false)
        precondition(revokeReady.wait(timeout: .now() + 5) == .success)
        let revokingClient = CompanionClient(pair: pair), revokedClientDone = DispatchSemaphore(value: 0)
        revokingClient.recover(cancelled: { false }, endpoint: .hostPort(host: "127.0.0.1", port: revoking.port!)) {
            guard case .localOnly = $0 else { fatalError("Revoked helper must fall back") }; revokedClientDone.signal()
        }
        precondition(invoked.wait(timeout: .now() + 5) == .success)
        revoking.stop()
        precondition(revoked.wait(timeout: .now() + 5) == .success)
        precondition(revokedClientDone.wait(timeout: .now() + 5) == .success)
        print("Passed: encryption, tampering, wrong pair, identity binding, stale request, fixed command, real loopback coordination, fragmented frames, repeated click, remote failure, unavailable fallback, sleep cancellation, revocation. No UC services restarted.")
    }
}
