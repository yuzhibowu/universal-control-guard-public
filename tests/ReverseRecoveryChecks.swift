import Foundation
import Network

final class ReverseCounts {
 private let lock = NSLock()
 private var air = 0, mini = 0
 func addAir() { lock.lock(); air += 1; lock.unlock() }
 func addMini() { lock.lock(); mini += 1; lock.unlock() }
 func values() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (air,mini) }
}
@main enum ReverseChecks {
 static func main() throws {
  let now=Date(), pair=try CompanionPair.create()
  precondition(pair.serviceName != pair.hostServiceName)
  var gate=ReverseIntentGate()
  precondition(gate.assess(since:now,now:now,available:false,budgetAllows:true) == .reject)
  precondition(gate.assess(since:now.addingTimeInterval(-21),now:now,available:true,budgetAllows:true) == .reject)
  precondition(gate.assess(since:now.addingTimeInterval(21),now:now,available:true,budgetAllows:true) == .reject)
  precondition(gate.assess(since:now,now:now,available:true,budgetAllows:false) == .reject)
  precondition(gate.assess(since:now,now:now,available:true,budgetAllows:true) == .start)
  precondition(gate.assess(since:now,now:now.addingTimeInterval(1),available:true,budgetAllows:true) == .duplicate)
  let counts=ReverseCounts(), airReady=DispatchSemaphore(value:0), hostReady=DispatchSemaphore(value:0), completed=DispatchSemaphore(value:0)
  let air=CompanionServer(pair:pair,recover:{ _,_,done in counts.addAir();done(.success(())) },status:{ if $0.hasPrefix("已待命") {airReady.signal()} })
  try air.start(advertise:false); precondition(airReady.wait(timeout:.now()+5) == .success)
  let airEndpoint=NWEndpoint.hostPort(host:"127.0.0.1",port:air.port!)
  var hostGate=ReverseIntentGate()
  let host=CompanionServer(pair:pair,recover:{ _,_,done in done(.failure(UCError.message("direct restart rejected"))) },inspect:{ request,done in
   guard request.kind == "requestRecovery",let since=request.requestedEnd else {done(.failure(UCError.message("bad request")));return}
   let decision=hostGate.assess(since:since,now:Date(),available:true,budgetAllows:true)
   done(.success(try! JSONEncoder().encode(RecoveryRequestReply(accepted:decision != .reject,detail:"fixture"))))
   if decision == .start {
    let client=CompanionClient(pair:pair)
    client.recover(cancelled:{false},endpoint:airEndpoint) { result in
     guard case .recovered=result else {fatalError("Host must recover Air first")}
     counts.addMini();completed.signal()
    }
   }
  },capabilities:"requestRecovery",status:{ if $0.hasPrefix("已待命") {hostReady.signal()} })
  try host.start(advertise:false);precondition(hostReady.wait(timeout:.now()+5) == .success)
  let hostEndpoint=NWEndpoint.hostPort(host:"127.0.0.1",port:host.port!)
  func request(_ credentials:CompanionPair, kind:String="requestRecovery", since:Date=Date()) -> CompanionOutcome {
   let done=DispatchSemaphore(value:0),client=CompanionClient(pair:credentials,kind:kind,requestedEnd:since,targetHost:true)
   var result:CompanionOutcome?
   client.recover(cancelled:{false},endpoint:hostEndpoint) {result=$0;done.signal()}
   precondition(done.wait(timeout:.now()+10) == .success);return result!
  }
  guard case .observed(let ack)=request(pair),let payload=ack.payload else {fatalError("Air request not acknowledged")}
  precondition(try! JSONDecoder().decode(RecoveryRequestReply.self,from:payload).accepted)
  precondition(completed.wait(timeout:.now()+10) == .success)
  guard case .observed=request(pair) else {fatalError("Duplicate should be acknowledged")}
  precondition(counts.values().0 == 1 && counts.values().1 == 1,"Only one coordinated round for duplicate triggers")
  guard case .localOnly=request(try CompanionPair.create()) else {fatalError("Unpaired request must fail")}
  guard case .observed(let expired)=request(pair,since:Date().addingTimeInterval(-25)),let data=expired.payload else {fatalError("Missing rejection")}
  precondition(!(try! JSONDecoder().decode(RecoveryRequestReply.self,from:data).accepted))
  guard case .localOnly=request(pair,kind:"recover") else {fatalError("Direct remote restart cannot bypass host")}
  precondition(counts.values().0 == 1 && counts.values().1 == 1)
  host.stop();air.stop()
  print("Passed: distinct roles, fresh paired request, expiry, busy/budget guards, duplicate coalescing, host-to-Air recovery without deadlock, rejected direct restart and wrong pair. No real UC processes touched.")
 }
}
