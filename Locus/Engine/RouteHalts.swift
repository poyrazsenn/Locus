import CoreLocation
import Foundation

/// A place along a route where the follower may have to stop: a traffic light
/// (stop only while it is red) or a stop the user added (always stop and wait).
struct RouteHalt {
    enum Kind {
        /// Signal with its own cycle: green for `green` seconds out of every
        /// `cycle`, shifted by `phase` so neighbouring lights aren't in sync.
        case trafficLight(cycle: TimeInterval, green: TimeInterval, phase: TimeInterval)
        /// User stop: wait this long before driving on.
        case waypoint(wait: TimeInterval)
    }

    /// Metres from the start of the route.
    let distance: CLLocationDistance
    let kind: Kind

    static func light(at distance: CLLocationDistance) -> RouteHalt {
        let cycle = Double.random(in: 60...120)
        return RouteHalt(
            distance: distance,
            kind: .trafficLight(
                cycle: cycle,
                green: cycle * Double.random(in: 0.4...0.55),
                phase: Double.random(in: 0..<cycle)
            )
        )
    }

    var isLight: Bool {
        if case .trafficLight = kind { return true }
        return false
    }
}

/// Walks a route's halts in order and says how fast the follower may go so it
/// stops exactly at a red light or a user stop, and when it may leave again.
struct HaltTracker {
    enum Phase: Equatable {
        case driving
        /// Stopped (or braking) for a red light.
        case redLight
        /// Waiting at a user stop.
        case waiting
    }

    private(set) var halts: [RouteHalt]
    private var index = 0
    /// For the next halt: nil = not decided yet, else the time it may be passed.
    private var holdUntil: TimeInterval?
    private var decidedToPass = false
    private(set) var phase: Phase = .driving

    init(halts: [RouteHalt]) {
        self.halts = halts.sorted { $0.distance < $1.distance }
    }

    /// Adds halts that arrived late (traffic lights load in the background),
    /// keeping only those still ahead.
    mutating func merge(_ more: [RouteHalt], travelled: CLLocationDistance) {
        let ahead = more.filter { $0.distance > travelled + 5 }
        guard !ahead.isEmpty else { return }
        let current = index < halts.count ? halts[index] : nil
        var remaining = Array(halts[index...])
        remaining.append(contentsOf: ahead)
        remaining.sort { $0.distance < $1.distance }
        halts = remaining
        index = 0
        // Keep the decision about the halt we were already approaching.
        if let current, halts.first?.distance != current.distance {
            holdUntil = nil
            decidedToPass = false
        }
    }

    /// Top speed allowed right now (m/s), given distance travelled, current
    /// speed and simulated clock. `.infinity` when nothing ahead needs a stop.
    mutating func limit(
        travelled: CLLocationDistance,
        speed: CLLocationSpeed,
        clock: TimeInterval,
        braking: Double
    ) -> CLLocationSpeed {
        // Drop halts we've driven past.
        while index < halts.count, halts[index].distance < travelled - 0.5 {
            advance()
        }
        guard index < halts.count else {
            phase = .driving
            return .infinity
        }
        let halt = halts[index]
        let gap = halt.distance - travelled

        switch halt.kind {
        case .waypoint(let wait):
            if gap <= 1.5 && speed < 0.3 {
                if holdUntil == nil { holdUntil = clock + wait }
                phase = .waiting
                if clock >= holdUntil! {
                    advance()
                    phase = .driving
                    return limit(travelled: travelled, speed: speed, clock: clock, braking: braking)
                }
                return 0
            }
            phase = .driving
            return Self.stoppingSpeed(gap: gap, braking: braking)

        case .trafficLight(let cycle, let green, let phase0):
            if decidedToPass {
                phase = .driving
                return .infinity
            }
            if holdUntil == nil {
                // Decide once the light is within braking distance (+ margin).
                let decideAt = speed * speed / (2 * braking) + 25
                guard gap <= decideAt else {
                    phase = .driving
                    return .infinity
                }
                let position = (clock + phase0).truncatingRemainder(dividingBy: cycle)
                let eta = gap / max(speed, 1)
                if position < green && position + eta < green {
                    decidedToPass = true
                    phase = .driving
                    return .infinity
                }
                // Red now, or turns red before we get there: wait for the next green.
                holdUntil = clock + (cycle - position)
            }
            if clock >= holdUntil! {
                advance()
                phase = .driving
                return limit(travelled: travelled, speed: speed, clock: clock, braking: braking)
            }
            phase = .redLight
            return Self.stoppingSpeed(gap: gap, braking: braking)
        }
    }

    private mutating func advance() {
        index += 1
        holdUntil = nil
        decidedToPass = false
    }

    /// Speed from which braking at `braking` stops ~1 m before the halt.
    private static func stoppingSpeed(gap: CLLocationDistance, braking: Double) -> CLLocationSpeed {
        (2 * braking * max(0, gap - 1)).squareRoot()
    }
}

/// Traffic signals from OpenStreetMap (Overpass API) along a route. Free and
/// keyless; one request per route.
enum TrafficLightService {
    private static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ]
    /// Route length per bounding box in the query.
    private static let chunkLength: CLLocationDistance = 3_000
    /// Long trips: only look up the first this many boxes (~450 km).
    private static let maxChunks = 150
    /// How far a signal may be from the route line and still count.
    private static let matchRadius: CLLocationDistance = 15
    /// Signals closer than this along the route are one junction.
    private static let clusterGap: CLLocationDistance = 40

    enum LightError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Couldn't load traffic lights from OpenStreetMap." }
    }

    /// Distances along `path` (metres from its start) of traffic lights.
    static func lights(
        along path: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance]
    ) async throws -> [CLLocationDistance] {
        guard path.count >= 2 else { return [] }
        let query = overpassQuery(path: path, cumulative: cumulative)
        let nodes = try await fetch(query)
        let matched = match(nodes, to: path, cumulative: cumulative).sorted()

        var clustered: [CLLocationDistance] = []
        for d in matched where clustered.last.map({ d - $0 >= clusterGap }) ?? true {
            clustered.append(d)
        }
        // A light right at the start or finish only gets in the way.
        let total = cumulative.last ?? 0
        return clustered.filter { $0 > 20 && $0 < total - 20 }
    }

    // MARK: - Query

    private static func overpassQuery(path: [CLLocationCoordinate2D], cumulative: [CLLocationDistance]) -> String {
        var boxes: [(s: Double, w: Double, n: Double, e: Double)] = []
        var start = 0
        while start < path.count - 1, boxes.count < maxChunks {
            var end = start + 1
            while end < path.count - 1, cumulative[end] - cumulative[start] < chunkLength {
                end += 1
            }
            let slice = path[start...end]
            let pad = 0.0003 // ~30 m
            boxes.append((
                s: slice.map(\.latitude).min()! - pad,
                w: slice.map(\.longitude).min()! - pad,
                n: slice.map(\.latitude).max()! + pad,
                e: slice.map(\.longitude).max()! + pad
            ))
            start = end
        }
        var statements = ""
        for b in boxes {
            let bbox = String(format: "%.5f,%.5f,%.5f,%.5f", b.s, b.w, b.n, b.e)
            statements += "node[\"highway\"=\"traffic_signals\"](\(bbox));"
            statements += "node[\"crossing\"=\"traffic_signals\"](\(bbox));"
        }
        return "[out:json][timeout:25];(\(statements));out skel qt;"
    }

    private static func fetch(_ query: String) async throws -> [CLLocationCoordinate2D] {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = "data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")

        for endpoint in endpoints {
            try Task.checkCancellation()
            var request = URLRequest(url: URL(string: endpoint)!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("LocusPlus/1.1 (iOS route simulator)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 30
            guard let result = try? await URLSession.shared.data(for: request),
                  (result.1 as? HTTPURLResponse)?.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
                  let elements = root["elements"] as? [[String: Any]] else { continue }
            return elements.compactMap { element in
                guard let lat = (element["lat"] as? NSNumber)?.doubleValue,
                      let lon = (element["lon"] as? NSNumber)?.doubleValue else { return nil }
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        throw LightError.unavailable
    }

    // MARK: - Matching

    /// Projects each signal onto the nearest route segment (within
    /// `matchRadius`) and returns how far along the route that is.
    private static func match(
        _ nodes: [CLLocationCoordinate2D],
        to path: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance]
    ) -> [CLLocationDistance] {
        // Grid of ~220 m cells → segment indices, so each signal only checks
        // nearby segments instead of the whole route.
        let cell = 0.002
        struct Key: Hashable { let x: Int, y: Int }
        func key(_ lat: Double, _ lon: Double) -> Key { Key(x: Int(floor(lon / cell)), y: Int(floor(lat / cell))) }

        var grid: [Key: [Int]] = [:]
        for i in 0..<(path.count - 1) {
            let a = path[i], b = path[i + 1]
            let k1 = key(min(a.latitude, b.latitude), min(a.longitude, b.longitude))
            let k2 = key(max(a.latitude, b.latitude), max(a.longitude, b.longitude))
            // Very long straight segments: cap cells so a bad point can't explode this.
            guard (k2.x - k1.x + 1) * (k2.y - k1.y + 1) <= 400 else { continue }
            for x in k1.x...k2.x {
                for y in k1.y...k2.y {
                    grid[Key(x: x, y: y), default: []].append(i)
                }
            }
        }

        var result: [CLLocationDistance] = []
        for node in nodes {
            let k = key(node.latitude, node.longitude)
            var candidates = Set<Int>()
            for dx in -1...1 {
                for dy in -1...1 {
                    candidates.formUnion(grid[Key(x: k.x + dx, y: k.y + dy)] ?? [])
                }
            }
            // Local flat projection around the signal, in metres.
            let mPerLat = 111_320.0
            let mPerLon = 111_320.0 * cos(node.latitude * .pi / 180)
            func xy(_ c: CLLocationCoordinate2D) -> (Double, Double) {
                ((c.longitude - node.longitude) * mPerLon, (c.latitude - node.latitude) * mPerLat)
            }
            var best: (gap: Double, along: CLLocationDistance)?
            for i in candidates {
                let (ax, ay) = xy(path[i]), (bx, by) = xy(path[i + 1])
                let dx = bx - ax, dy = by - ay
                let len2 = dx * dx + dy * dy
                let t = len2 > 0 ? min(1, max(0, -(ax * dx + ay * dy) / len2)) : 0
                let px = ax + dx * t, py = ay + dy * t
                let gap = (px * px + py * py).squareRoot()
                guard gap <= matchRadius else { continue }
                let along = cumulative[i] + (cumulative[i + 1] - cumulative[i]) * t
                if best == nil || gap < best!.gap { best = (gap, along) }
            }
            if let best { result.append(best.along) }
        }
        return result
    }
}

/// Real GPS never sits perfectly still: the fix wanders a few metres. This
/// adds slowly drifting noise (Ornstein–Uhlenbeck) to what the phone is told,
/// while the app keeps the exact position for routing and the map.
struct GPSDrift {
    /// Typical offset (metres).
    var sigma: Double = 2.5
    /// How quickly the offset changes direction (seconds).
    var tau: Double = 20

    private var east: Double = 0
    private var north: Double = 0
    private var last = Date()

    mutating func reset() {
        east = 0
        north = 0
        last = Date()
    }

    mutating func apply(to coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let now = Date()
        let dt = min(max(now.timeIntervalSince(last), 0), 60)
        last = now
        let decay = exp(-dt / tau)
        let spread = sigma * (1 - decay * decay).squareRoot()
        east = east * decay + spread * Self.gaussian()
        north = north * decay + spread * Self.gaussian()

        let dLat = north / 6_378_137 * 180 / .pi
        let dLon = east / (6_378_137 * cos(coordinate.latitude * .pi / 180)) * 180 / .pi
        return CLLocationCoordinate2D(latitude: coordinate.latitude + dLat, longitude: coordinate.longitude + dLon)
    }

    private static func gaussian() -> Double {
        let u1 = Double.random(in: Double.ulpOfOne..<1)
        let u2 = Double.random(in: 0..<1)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}
