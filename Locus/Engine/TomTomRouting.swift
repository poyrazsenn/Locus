import CoreLocation
import Foundation

/// A stretch of route with its own top speed: a posted speed limit or a live
/// traffic jam. Distances are metres from the start of the route.
struct SpeedZone {
    enum Kind { case speedLimit, traffic }

    let start: CLLocationDistance
    let end: CLLocationDistance
    /// Metres per second.
    let maxSpeed: CLLocationSpeed
    let kind: Kind
}

/// Driving routes from TomTom (Orbis Maps Routing v2) with live traffic and
/// speed limits. Only used when the user adds their own API key in Settings.
enum TomTomRouting {
    private static let keyDefaultsKey = "locus.tomtomKey"

    static var apiKey: String? {
        get {
            let key = UserDefaults.standard.string(forKey: keyDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (key?.isEmpty ?? true) ? nil : key
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: keyDefaultsKey)
        }
    }

    static var isConfigured: Bool { apiKey != nil }

    enum TomTomError: LocalizedError {
        case http(Int, String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .http(403, _), .http(401, _):
                return "TomTom rejected the API key. Check it in Settings."
            case .http(let code, let detail):
                return "TomTom error \(code)\(detail.isEmpty ? "" : ": \(detail)")"
            case .badResponse:
                return "TomTom sent a route Locus couldn't read."
            }
        }
    }

    /// Route From → stops → To. `departAt` (future) plans with the traffic
    /// TomTom predicts for that time instead of right now.
    static func route(
        through points: [CLLocationCoordinate2D],
        departAt: Date? = nil,
        key: String
    ) async throws -> RouteBuilder.RouteOption {
        let locations = points
            .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
            .joined(separator: ":")
        var components = URLComponents(string: "https://api.tomtom.com/maps/orbis/routing/calculateRoute/\(locations)/json")!
        var items = [
            URLQueryItem(name: "apiVersion", value: "2"),
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "traffic", value: "live"),
            URLQueryItem(name: "travelMode", value: "car"),
            URLQueryItem(name: "routeType", value: "fast"),
            URLQueryItem(name: "sectionType", value: "traffic"),
            URLQueryItem(name: "sectionType", value: "speedLimit"),
        ]
        if let departAt, departAt > Date().addingTimeInterval(60) {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            formatter.timeZone = .current
            items.append(URLQueryItem(name: "departAt", value: formatter.string(from: departAt)))
        }
        components.queryItems = items
        // URLComponents leaves "+" (time zone offset) unescaped; the server would read it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw TomTomError.http(status, errorDetail(data))
        }
        guard let option = parse(data) else { throw TomTomError.badResponse }
        return option
    }

    // MARK: - Parsing

    /// Parsed leniently with JSONSerialization so a missing optional field
    /// (e.g. no speed limit on a road) never throws away the whole route.
    static func parse(_ data: Data) -> RouteBuilder.RouteOption? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let routes = root["routes"] as? [[String: Any]],
              let route = routes.first else { return nil }

        var points: [CLLocationCoordinate2D] = []
        /// Index of the last point of each leg (= where each stop is).
        var legEnds: [Int] = []
        for leg in route["legs"] as? [[String: Any]] ?? [] {
            var legPoints: [CLLocationCoordinate2D] = []
            if let raw = leg["points"] as? [[String: Any]] {
                legPoints = raw.compactMap { p in
                    guard let lat = number(p["latitude"]), let lon = number(p["longitude"]) else { return nil }
                    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
                }
            } else if let encoded = leg["encodedPolyline"] as? String {
                let precision = Int(number(leg["encodedPolylinePrecision"]) ?? 7)
                legPoints = decodePolyline(encoded, precision: precision)
            }
            points.append(contentsOf: legPoints)
            legEnds.append(points.count - 1)
        }
        guard points.count >= 2 else { return nil }

        let cumulative = RouteBuilder.cumulativeDistances(points)
        func distance(atIndex value: Any?) -> CLLocationDistance? {
            guard let i = number(value).map(Int.init), !cumulative.isEmpty else { return nil }
            return cumulative[min(max(i, 0), cumulative.count - 1)]
        }

        var zones: [SpeedZone] = []
        for section in route["sections"] as? [[String: Any]] ?? [] {
            guard let type = section["sectionType"] as? String,
                  let start = distance(atIndex: section["startPointIndex"]),
                  let end = distance(atIndex: section["endPointIndex"]),
                  end > start else { continue }
            switch type.uppercased() {
            case "TRAFFIC":
                // Closures are routed around already; nothing to slow for.
                if (section["simpleCategory"] as? String)?.uppercased() == "ROAD_CLOSURE" { continue }
                let kmh = number(section["effectiveSpeedInKmh"])
                    ?? ((number(section["magnitudeOfDelay"]) ?? 0) >= 3 ? 10 : 25)
                zones.append(SpeedZone(start: start, end: end, maxSpeed: max(kmh, 5) / 3.6, kind: .traffic))
            case "SPEED_LIMIT":
                guard let kmh = speedLimit(in: section), kmh > 0 else { continue }
                zones.append(SpeedZone(start: start, end: end, maxSpeed: kmh / 3.6, kind: .speedLimit))
            default:
                continue
            }
        }

        let summary = route["summary"] as? [String: Any] ?? [:]
        let length = number(summary["lengthInMeters"]) ?? cumulative.last ?? 0
        let time = number(summary["travelTimeInSeconds"]) ?? 0
        let delay = number(summary["trafficDelayInSeconds"]) ?? 0
        var option = RouteBuilder.RouteOption(
            name: "TomTom · live traffic",
            coordinates: points,
            distance: length,
            expectedTravelTime: time,
            trafficDelay: delay,
            speedZones: zones
        )
        option.stopDistances = legEnds.dropLast().map { cumulative[max(0, $0)] }
        return option
    }

    /// The speed limit field's exact name isn't documented for v2, so take the
    /// first numeric field that looks like one (e.g. `maxSpeedLimitInKmh`).
    private static func speedLimit(in section: [String: Any]) -> Double? {
        for name in ["maxSpeedLimitInKmh", "speedLimitInKmh", "maxSpeedInKmh"] {
            if let v = number(section[name]) { return v }
        }
        for (name, value) in section where name.lowercased().contains("speedlimit") {
            if let v = number(value) { return v }
            if let nested = value as? [String: Any], let v = number(nested["value"]) { return v }
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    private static func errorDetail(_ data: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        if let detailed = root["detailedError"] as? [String: Any], let message = detailed["message"] as? String {
            return message
        }
        if let error = root["error"] as? [String: Any], let message = error["description"] as? String {
            return message
        }
        return (root["errorText"] as? String) ?? ""
    }

    /// Google-style encoded polyline with a configurable precision.
    static func decodePolyline(_ encoded: String, precision: Int) -> [CLLocationCoordinate2D] {
        let bytes = Array(encoded.utf8)
        let factor = pow(10.0, Double(precision))
        var index = 0, lat = 0, lon = 0
        var result: [CLLocationCoordinate2D] = []

        func next() -> Int? {
            var shift = 0, value = 0
            while index < bytes.count {
                let b = Int(bytes[index]) - 63
                index += 1
                value |= (b & 0x1F) << shift
                shift += 5
                if b < 0x20 {
                    return (value & 1) != 0 ? ~(value >> 1) : (value >> 1)
                }
            }
            return nil
        }

        while index < bytes.count {
            guard let dLat = next(), let dLon = next() else { break }
            lat += dLat
            lon += dLon
            result.append(CLLocationCoordinate2D(latitude: Double(lat) / factor, longitude: Double(lon) / factor))
        }
        return result
    }
}
