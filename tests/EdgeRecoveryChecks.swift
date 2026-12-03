import Foundation
@main enum EdgeChecks {
 static func main() {
  let base = Date(timeIntervalSince1970: 1000)
  var p = EdgePushDetector()
  func sample(_ distance: CGFloat, _ t: Double, allowed: Bool = true) -> Date? {
   p.sample(distance: distance, allowed: allowed, now: base.addingTimeInterval(t))
  }
  precondition(sample(0,0) == nil)
  for i in 1...20 { precondition(sample(0,Double(i)/10) == nil, "Dwelling is not repeated pushing") }
  for i in 0..<3 {
   _ = sample(50,Double(i+3)); precondition(sample(0,Double(i+3)+0.2) == nil)
  }
  _ = sample(50,6); precondition(sample(0,6.2) == base.addingTimeInterval(3.2))
  precondition(sample(0,6.3) == nil, "Only one request for one gesture")
  _ = sample(50,7); _ = sample(0,7.2)
  _ = sample(50,8); _ = sample(0,8.2)
  _ = sample(0,9,allowed:false)
  _ = sample(50,10); precondition(sample(0,10.2) == nil, "Dragging/disabled monitoring resets the sequence")
  _ = sample(50,30);precondition(sample(0,30.2) == nil,"Slow unrelated visits expire")
  var small = EdgePushDetector()
  for i in 0..<4 {
   _ = small.sample(distance: 13, allowed: true, now: base.addingTimeInterval(Double(i)))
   let result = small.sample(distance: 2, allowed: true, now: base.addingTimeInterval(Double(i)+0.2))
   precondition((result != nil) == (i == 3), "Small repeated pushes must be recognized")
  }
  var hold = EdgePushDetector()
  for i in 0...11 {
   let t = Double(i)*0.12
   let result = hold.sample(distance: 0, allowed: true, now: base.addingTimeInterval(t), motion: true)
   precondition((result != nil) == (i == 10), "Continued mouse movement against the edge triggers after 1.2 seconds")
  }
  var still = EdgePushDetector()
  for i in 0...40 {
   precondition(still.sample(distance: 0, allowed: true, now: base.addingTimeInterval(Double(i)*0.12), motion: false) == nil,
                "Resting at the bottom does not trigger")
  }
  var lateral = EdgePushDetector()
  for i in 0...40 {
   let result = lateral.sample(distance: 0, allowed: true, now: base.addingTimeInterval(Double(i)*0.12), motion: i % 3 != 0)
   precondition(result == nil, "Broken movement sequences cannot accumulate sustained pressure")
  }
  print("Passed: dwell, four deliberate returns, single trigger, excluded interactions, expired gesture. No real pointer moved.")
 }
}
