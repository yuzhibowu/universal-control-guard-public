import Foundation
import Network

@main enum DiagnosticChecks {
 static func main() throws {
  let pair = try CompanionPair.create(), incident = UUID(), end = Date()
  let status = CompanionStatus(capturedAt: end, version: "fixture", system: "fixture", pids: [10], disabled: false)
  let snapshot = DiagnosticSnapshot(incident: incident, role: "Air", requestedEnd: end, status: status,
    signals: [DiagnosticSignal(at: end.addingTimeInterval(-1), pid: 10, stage: "CONN", event: "connectionFailure")], truncated: false, error: nil)
  try snapshot.validate(incident: incident, end: end)
  precondition((try? snapshot.validate(incident: UUID(), end: end)) == nil)
  precondition((try? snapshot.validate(incident: incident, end: end.addingTimeInterval(1))) == nil)
  precondition(DiagnosticCollector.classify(category: "CONN", message: "IDS AAAAAAAA: Connection Failure: private content") == "connectionFailure")
  precondition(DiagnosticCollector.classify(category: "keyboard", message: "typed words Target Ready") == nil)
  precondition(DiagnosticCollector.classify(category: "EVNT", message: "typed words") == nil)
  let json = try JSONEncoder().encode(snapshot)
  let packet = try CompanionCodec.seal(CompanionMessage(id: UUID(), kind: "diagnose", payload: json, incident: incident), pair: pair)
  precondition(packet.count < CompanionCodec.limit)
  let ready = DispatchSemaphore(value: 0)
  let server = CompanionServer(pair: pair, recover: { _, _, _ in fatalError("A read-only probe must never run recovery") }, inspect: { request, completion in
    do {
     if request.kind == "status" { completion(.success(try JSONEncoder().encode(status))) }
     else if request.kind == "diagnose", request.incident == incident, request.requestedEnd == end { completion(.success(json)) }
     else { completion(.failure(UCError.message("invalid diagnostic window"))) }
    } catch { completion(.failure(error)) }
  }, status: { if $0.hasPrefix("已待命") { ready.signal() } })
  try server.start(advertise: false)
  precondition(ready.wait(timeout: .now()+5) == .success)
  let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: server.port!)
  func query(_ credentials: CompanionPair, kind: String, id: UUID? = nil, window: Date? = nil) -> CompanionOutcome {
   let client = CompanionClient(pair: credentials, kind: kind, incident: id, requestedEnd: window)
   let done = DispatchSemaphore(value: 0)
   var result: CompanionOutcome?
   client.recover(cancelled: { false }, endpoint: endpoint) { result = $0; done.signal() }
   precondition(done.wait(timeout: .now()+10) == .success)
   return result!
  }
  guard case .observed(let pulse) = query(pair, kind: "status"), let data = pulse.payload else { fatalError("Missing heartbeat") }
  precondition(try! JSONDecoder().decode(CompanionStatus.self, from: data).pids == [10])
  guard case .observed(let report) = query(pair, kind: "diagnose", id: incident, window: end), let data = report.payload else { fatalError("Missing diagnostic") }
  try JSONDecoder().decode(DiagnosticSnapshot.self, from: data).validate(incident: incident, end: end)
  guard case .localOnly = query(try CompanionPair.create(), kind: "status") else { fatalError("Wrong pair allowed") }
  guard case .localOnly = query(pair, kind: "diagnose", id: UUID(), window: end) else { fatalError("Invalid request should fail") }
  server.stop()
  let legacyReady = DispatchSemaphore(value: 0)
  let legacy = CompanionServer(pair: pair, recover: { _, _, _ in fatalError("Capability detection cannot restart an old helper") }, status: { if $0.hasPrefix("已待命") { legacyReady.signal() } })
  try legacy.start(advertise: false)
  precondition(legacyReady.wait(timeout: .now()+5) == .success)
  let oldClient = CompanionClient(pair: pair, kind: "status"), oldDone = DispatchSemaphore(value: 0)
  oldClient.recover(cancelled: { false }, endpoint: .hostPort(host: "127.0.0.1", port: legacy.port!)) {
   guard case .unsupported = $0 else { fatalError("Old helpers must be distinguished from offline helpers") }; oldDone.signal()
  }
  precondition(oldDone.wait(timeout: .now()+10) == .success)
  legacy.stop()
  let root = URL(fileURLWithPath: "/private/tmp/ucguard-diagnostic-files-"+UUID().uuidString)
  let log = try EventLog(root: root)
  try IncidentFiles.save(snapshot, incident: incident, name: "air-before", log: log)
  let file = log.folder.appendingPathComponent("incidents/"+incident.uuidString+"/air-before.json")
  let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as! NSNumber
  precondition(permissions.intValue == 0o600)
  print("Passed: authenticated read-only heartbeat, paired diagnostic correlation, wrong pair, invalid window, old helper compatibility, payload bound, marker-only logs and private files. No recovery executed.")
 }
}
