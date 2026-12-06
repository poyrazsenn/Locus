import ActivityKit
import Foundation

/// Live Activity for a route being followed: shared by the app (which starts
/// and updates it) and the widget extension (which draws it).
struct RouteActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, Hashable {
            case driving, traffic, redLight, waiting, paused
        }

        var speedKmh: Double
        /// 0...1 along the route.
        var progress: Double
        var remainingMeters: Double
        var phase: Phase
    }

    /// Where the route ends, e.g. "Kadıköy" or "Dropped pin".
    var destination: String
    /// SF Symbol of the travel mode.
    var modeIcon: String
}
