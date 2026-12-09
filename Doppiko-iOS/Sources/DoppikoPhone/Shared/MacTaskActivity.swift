import ActivityKit
import Foundation

struct MacTaskActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let complete: Bool
    }
    let startedAt: Date
}
