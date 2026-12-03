// Standalone read-only research probe, not an app or installed service.
import Foundation
import OSLog

do {
    let store = try OSLogStore.local()
    let position = store.position(date: Date().addingTimeInterval(-900))
    let predicate = NSPredicate(format: "subsystem == %@", "com.apple.universalcontrol")
    let entries = try store.getEntries(at: position, matching: predicate)
    var count = 0
    var categories = Set<String>()
    for case let entry as OSLogEntryLog in entries {
        count += 1
        categories.insert(entry.category)
    }
    print("OSLogStore.local: readable, UC entries in last 15 minutes: \(count)")
    print("Categories: \(categories.sorted().joined(separator: ", "))")
} catch {
    print("OSLogStore.local failed: \(error)")
    exit(1)
}
