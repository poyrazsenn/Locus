import CoreLocation
import Foundation

/// How fast a route can be driven at each point, so the follower slows for
/// bends instead of taking a 90° corner at cruise speed.
///
/// Each vertex gets a limit from the road's curvature (v = √(a·R), the speed at
/// which sideways acceleration stays at `lateralAccel`). A backward pass then
/// lowers limits before each slow spot so there is room to brake at
/// `braking`. Between vertices v² is interpolated linearly, which is exactly
/// constant deceleration.
struct SpeedProfile {
    let cumulative: [CLLocationDistance]
    private(set) var limits: [CLLocationSpeed]

    struct Dynamics {
        /// Comfortable sideways acceleration in bends (m/s²).
        var lateralAccel: Double
        /// Comfortable braking (m/s²).
        var braking: Double
        /// Comfortable acceleration (m/s²).
        var acceleration: Double
        /// Slowest a bend is taken (m/s), so tiny polyline wiggles don't stop the car.
        var minBendSpeed: CLLocationSpeed
        /// Speed when arriving at the end of the route (m/s).
        var arrivalSpeed: CLLocationSpeed

        static func of(_ mode: TravelMode) -> Dynamics {
            switch mode {
            case .drive:
                return Dynamics(lateralAccel: 2.5, braking: 2.5, acceleration: 2.0, minBendSpeed: 4.5, arrivalSpeed: 1.5)
            case .cycle:
                return Dynamics(lateralAccel: 2.0, braking: 1.5, acceleration: 1.0, minBendSpeed: 2.5, arrivalSpeed: 1.0)
            case .run:
                return Dynamics(lateralAccel: 3.0, braking: 1.5, acceleration: 1.0, minBendSpeed: 2.0, arrivalSpeed: 0.8)
            case .walk:
                return Dynamics(lateralAccel: 3.0, braking: 1.0, acceleration: 0.8, minBendSpeed: 1.0, arrivalSpeed: 0.6)
            }
        }
    }

    /// Distance looked back / ahead when measuring how sharply the road turns.
    /// Long enough to ignore polyline noise, short enough to see an intersection.
    private static let bendWindow: CLLocationDistance = 25

    /// - Parameters:
    ///   - topSpeed: Top speed where no speed limit is known.
    ///   - zones: Posted limits and live traffic jams (TomTom), in metres along `path`.
    ///   - limitCeiling: Never go faster than this, even where the posted limit is higher.
    init(
        path: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance],
        topSpeed: CLLocationSpeed,
        zones: [SpeedZone] = [],
        limitCeiling: CLLocationSpeed = .infinity,
        dynamics: Dynamics
    ) {
        self.cumulative = cumulative
        let n = path.count
        var limits = [CLLocationSpeed](repeating: topSpeed, count: n)
        guard n >= 2, let total = cumulative.last else {
            self.limits = limits
            return
        }

        // Posted limits replace the generic top speed (drivers sit a touch
        // over); jams cap whatever is there. A zone also caps the vertex where
        // its segment starts, so a short zone between two vertices isn't missed.
        for zone in zones.filter({ $0.kind == .speedLimit }) + zones.filter({ $0.kind == .traffic }) {
            var first = Self.vertex(atOrBefore: zone.start, cumulative: cumulative)
            if cumulative[first] < zone.start, first + 1 < n, cumulative[first + 1] <= zone.end {
                first += 1
            }
            var i = first
            while i < n, cumulative[i] <= zone.end || i == first {
                switch zone.kind {
                case .speedLimit:
                    limits[i] = min(zone.maxSpeed * 1.05, limitCeiling)
                case .traffic:
                    limits[i] = min(limits[i], zone.maxSpeed)
                }
                i += 1
            }
        }

        // Curvature limit at every inner vertex.
        let w = Self.bendWindow
        for i in 1..<(n - 1) {
            let s = cumulative[i]
            let back = min(w, s)
            let ahead = min(w, total - s)
            guard back > 1, ahead > 1 else { continue }
            let p0 = Self.point(at: s - back, path: path, cumulative: cumulative)
            let p2 = Self.point(at: s + ahead, path: path, cumulative: cumulative)
            let turn = Self.turnAngle(p0, path[i], p2)
            guard turn > 0.05 else { continue } // < ~3°: effectively straight
            // Radius of the circle through the two chords around the vertex.
            let chord = (back + ahead) / 2
            let radius = chord / (2 * sin(min(turn, .pi * 0.95) / 2))
            let bend = max(dynamics.minBendSpeed, (dynamics.lateralAccel * radius).squareRoot())
            limits[i] = min(limits[i], bend)
        }

        // Arrive gently, then make every limit reachable by braking.
        limits[n - 1] = min(limits[n - 1], dynamics.arrivalSpeed)
        for i in stride(from: n - 2, through: 0, by: -1) {
            let gap = cumulative[i + 1] - cumulative[i]
            let reachable = (limits[i + 1] * limits[i + 1] + 2 * dynamics.braking * gap).squareRoot()
            limits[i] = min(limits[i], reachable)
        }
        self.limits = limits
    }

    /// Speed limit at `distance`, where `segment` is the index of the vertex
    /// at or before it.
    func limit(at distance: CLLocationDistance, segment: Int) -> CLLocationSpeed {
        guard segment + 1 < limits.count else { return limits.last ?? 0 }
        let a = cumulative[segment]
        let b = cumulative[segment + 1]
        let t = b > a ? min(1, max(0, (distance - a) / (b - a))) : 1
        let va = limits[segment], vb = limits[segment + 1]
        return (va * va + (vb * vb - va * va) * t).squareRoot()
    }

    // MARK: - Geometry

    static func vertex(atOrBefore distance: CLLocationDistance, cumulative: [CLLocationDistance]) -> Int {
        var lo = 0, hi = cumulative.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumulative[mid] <= distance { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    static func point(
        at distance: CLLocationDistance,
        path: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance]
    ) -> CLLocationCoordinate2D {
        let lo = vertex(atOrBefore: distance, cumulative: cumulative)
        guard lo + 1 < path.count else { return path[path.count - 1] }
        let a = path[lo], b = path[lo + 1]
        let length = cumulative[lo + 1] - cumulative[lo]
        let t = length > 0 ? min(1, max(0, (distance - cumulative[lo]) / length)) : 0
        return CLLocationCoordinate2D(
            latitude: a.latitude + (b.latitude - a.latitude) * t,
            longitude: a.longitude + (b.longitude - a.longitude) * t
        )
    }

    /// Change of heading (radians, 0...π) going a → b → c.
    static func turnAngle(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ c: CLLocationCoordinate2D) -> Double {
        let h1 = bearing(a, b), h2 = bearing(b, c)
        var d = abs(h2 - h1).truncatingRemainder(dividingBy: 2 * .pi)
        if d > .pi { d = 2 * .pi - d }
        return d
    }

    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return atan2(y, x)
    }
}

/// Random traffic for driving: red lights / queues where the car stops, and
/// congestion where it crawls for a while. With live TomTom traffic, real jams
/// come from the route and only the red lights are random. Runs on simulated
/// time so a dropped tunnel doesn't eat a traffic jam.
struct TrafficSimulator {
    enum Event: Equatable {
        case none
        /// Stopped (red light, queue) until `until`.
        case stopped(until: TimeInterval)
        /// Crawling at `factor` × cruise until `until`.
        case slow(factor: Double, until: TimeInterval)
    }

    private(set) var event: Event = .none
    private var clock: TimeInterval = 0
    private var nextEventAt: CLLocationDistance
    private var isHighway: Bool
    private let randomSlowdowns: Bool
    /// Random "red light" stops; turned off once real lights (OSM) are known.
    var randomStops = true

    /// - Parameters:
    ///   - cruise: Typical speed at the start; above ~80 km/h counts as highway
    ///     (no red lights, rarer and longer slowdowns).
    ///   - randomSlowdowns: false when real jams come from live traffic data.
    init(cruise: CLLocationSpeed, randomSlowdowns: Bool = true) {
        isHighway = cruise > 22
        self.randomSlowdowns = randomSlowdowns
        nextEventAt = 0
        nextEventAt = nextGap()
    }

    /// Multiplier for cruise speed (0 = stopped) at `travelled` metres after `dt`
    /// seconds. `roadSpeed` is the top speed allowed here (limit / bend).
    mutating func factor(
        travelled: CLLocationDistance,
        remaining: CLLocationDistance,
        roadSpeed: CLLocationSpeed,
        dt: TimeInterval
    ) -> Double {
        clock += dt
        if event == .none { isHighway = roadSpeed > 22 }
        switch event {
        case .stopped(let until) where clock < until:
            return 0
        case .slow(let factor, let until) where clock < until:
            return factor
        case .stopped, .slow:
            event = .none
            nextEventAt = travelled + nextGap()
        case .none:
            break
        }

        // Don't start a jam right before arriving.
        guard travelled >= nextEventAt, remaining > 150 else { return 1 }
        let canStop = !isHighway && randomStops
        guard canStop || randomSlowdowns else {
            nextEventAt = travelled + nextGap()
            return 1
        }
        if canStop, !randomSlowdowns || Double.random(in: 0..<1) < 0.55 {
            event = .stopped(until: clock + Double.random(in: 8...45))
            return 0
        }
        let factor = isHighway ? Double.random(in: 0.3...0.7) : Double.random(in: 0.2...0.55)
        let duration = isHighway ? Double.random(in: 30...150) : Double.random(in: 15...75)
        event = .slow(factor: factor, until: clock + duration)
        return factor
    }

    private func nextGap() -> CLLocationDistance {
        isHighway ? Double.random(in: 2_500...9_000) : Double.random(in: 350...1_600)
    }
}
