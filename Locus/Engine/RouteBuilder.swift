import CoreLocation
import Foundation
import MapKit

enum RouteBuilder {
    enum RouteError: LocalizedError {
        case samePlace
        case noRoute(TravelMode)
        case tooManyPoints(Int)

        var errorDescription: String? {
            switch self {
            case .samePlace:
                return "Start and end are the same place. Pick a different end point."
            case .noRoute(let mode):
                return "Apple Maps couldn't find a \(mode == .drive ? "driving" : "walking") route between these points. Try moving them onto a road."
            case .tooManyPoints(let max):
                return "Too many drawn points to snap to roads (max \(max)). Draw fewer points or use the path as is."
            }
        }
    }

    /// MapKit throttles directions requests (~50/min), so cap snapped waypoints.
    static let maxSnapWaypoints = 25

    /// One route Apple Maps suggested between two points.
    struct RouteOption: Identifiable {
        let id = UUID()
        /// Main road the route uses, e.g. "D-100" (from MKRoute.name).
        let name: String
        let coordinates: [CLLocationCoordinate2D]
        let distance: CLLocationDistance
        /// Apple's / TomTom's estimate for this route, in seconds.
        let expectedTravelTime: TimeInterval
        /// Extra time from live traffic (TomTom only).
        var trafficDelay: TimeInterval = 0
        /// Posted speed limits and live jams along the route (TomTom only).
        var speedZones: [SpeedZone] = []
        /// Metres from the start where each in-between stop is reached.
        var stopDistances: [CLLocationDistance] = []

        /// Apple's average speed (m/s). Main roads/highways score higher than
        /// back streets, so this is also used as the follow speed when driving.
        var averageSpeed: CLLocationSpeed {
            expectedTravelTime > 0 ? distance / expectedTravelTime : 0
        }
    }

    /// All routes Apple Maps offers between two points, fastest first.
    ///
    /// Only the first route used to be requested, and for short trips Apple
    /// sometimes ranks a cut-through over back streets first. Asking for
    /// alternates lets the user pick the main-road option.
    static func roadRoutes(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: TravelMode
    ) async throws -> [RouteOption] {
        guard distance(start, end) > 5 else { throw RouteError.samePlace }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.transportType = mode.mkTransportType
        request.requestsAlternateRoutes = true
        request.highwayPreference = .any
        request.tollPreference = .any

        let response: MKDirections.Response
        do {
            response = try await MKDirections(request: request).calculate()
        } catch let error as MKError where error.code == .directionsNotFound {
            throw RouteError.noRoute(mode)
        }
        let options = response.routes.map { route in
            RouteOption(
                name: route.name,
                coordinates: coordinates(of: route.polyline),
                distance: route.distance,
                expectedTravelTime: route.expectedTravelTime
            )
        }
        .sorted { $0.expectedTravelTime < $1.expectedTravelTime }
        guard !options.isEmpty else { throw RouteError.noRoute(mode) }
        return options
    }

    /// Road route through From → stops → To (fastest leg each time), with
    /// where along it each stop is. Without stops this is just `roadRoutes`.
    static func roadRoutes(
        through points: [CLLocationCoordinate2D],
        mode: TravelMode
    ) async throws -> [RouteOption] {
        guard points.count > 2 else {
            return try await roadRoutes(from: points[0], to: points[points.count - 1], mode: mode)
        }
        var coords: [CLLocationCoordinate2D] = []
        var stopDistances: [CLLocationDistance] = []
        var distanceSum: CLLocationDistance = 0
        var timeSum: TimeInterval = 0
        var names: [String] = []
        for (i, (a, b)) in zip(points, points.dropFirst()).enumerated() {
            try Task.checkCancellation()
            // Two stops on the same spot: nothing to drive.
            guard distance(a, b) > 5 else {
                if i < points.count - 2 { stopDistances.append(length(of: coords)) }
                continue
            }
            let leg = try await roadRoutes(from: a, to: b, mode: mode)[0]
            coords.append(contentsOf: coords.isEmpty ? leg.coordinates : Array(leg.coordinates.dropFirst()))
            distanceSum += leg.distance
            timeSum += leg.expectedTravelTime
            if !leg.name.isEmpty, !names.contains(leg.name) { names.append(leg.name) }
            if i < points.count - 2 { stopDistances.append(length(of: coords)) }
        }
        guard coords.count >= 2 else { throw RouteError.samePlace }
        var option = RouteOption(
            name: names.prefix(2).joined(separator: ", "),
            coordinates: coords,
            distance: distanceSum,
            expectedTravelTime: timeSum
        )
        option.stopDistances = stopDistances
        return [option]
    }

    /// Fastest road / footpath route between two points (full polyline; the
    /// route follower interpolates by distance, so no pre-sampling is needed).
    static func roadRoute(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: TravelMode
    ) async throws -> [CLLocationCoordinate2D] {
        try await roadRoutes(from: start, to: end, mode: mode)[0].coordinates
    }

    /// Snaps a hand-drawn path to roads by routing between each pair of taps.
    static func roadRoute(
        through waypoints: [CLLocationCoordinate2D],
        mode: TravelMode
    ) async throws -> [CLLocationCoordinate2D] {
        let points = removingDuplicates(waypoints, within: 5)
        guard points.count >= 2 else { throw RouteError.samePlace }
        guard points.count <= maxSnapWaypoints else { throw RouteError.tooManyPoints(maxSnapWaypoints) }

        var result: [CLLocationCoordinate2D] = []
        for (a, b) in zip(points, points.dropFirst()) {
            try Task.checkCancellation()
            let leg = try await roadRoute(from: a, to: b, mode: mode)
            result.append(contentsOf: result.isEmpty ? leg : Array(leg.dropFirst()))
        }
        return result
    }

    static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: .init(), count: polyline.pointCount)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        return coords
    }

    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// Drops consecutive points closer than `meters` (keeps the last point).
    static func removingDuplicates(
        _ coordinates: [CLLocationCoordinate2D],
        within meters: CLLocationDistance = 0.5
    ) -> [CLLocationCoordinate2D] {
        guard var last = coordinates.first else { return [] }
        var result = [last]
        for coordinate in coordinates.dropFirst() where distance(last, coordinate) >= meters {
            result.append(coordinate)
            last = coordinate
        }
        if let end = coordinates.last, result.count > 1, distance(result[result.count - 1], end) > 0 {
            result[result.count - 1] = end
        }
        return result
    }

    /// Running distance from the first point; same count as `coordinates`.
    static func cumulativeDistances(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationDistance] {
        guard !coordinates.isEmpty else { return [] }
        var result: [CLLocationDistance] = [0]
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            result.append(result[result.count - 1] + distance(a, b))
        }
        return result
    }

    static func length(of coordinates: [CLLocationCoordinate2D]) -> CLLocationDistance {
        cumulativeDistances(coordinates).last ?? 0
    }

    static func sample(polyline: MKPolyline, every meters: CLLocationDistance) -> [CLLocationCoordinate2D] {
        sample(coordinates: coordinates(of: polyline), every: meters)
    }

    static func sample(coordinates: [CLLocationCoordinate2D], every meters: CLLocationDistance) -> [CLLocationCoordinate2D] {
        guard coordinates.count > 1 else { return coordinates }
        var sampled = [coordinates[0]]
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            let steps = max(1, Int(ceil(distance(a, b) / meters)))
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                sampled.append(CLLocationCoordinate2D(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                ))
            }
        }
        return sampled
    }
}

enum GPXCodec {
    static func parse(_ url: URL) throws -> [CLLocationCoordinate2D] {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let coords = try parse(text: String(decoding: data, as: UTF8.self))
        guard !coords.isEmpty else {
            throw NSError(domain: "Locus", code: 2, userInfo: [NSLocalizedDescriptionKey: "No track points found in GPX"])
        }
        return coords
    }

    /// Reads `<trkpt>` points, falling back to `<rtept>` then `<wpt>`.
    ///
    /// Only point elements are matched: the old `lat="…" … lon="…"` scan also hit
    /// `<bounds minlat=… maxlon=…>`, adding a bogus first point that made routes
    /// start somewhere else entirely. Attribute order and quote style don't matter.
    static func parse(text: String) throws -> [CLLocationCoordinate2D] {
        let element = try NSRegularExpression(pattern: #"<(trkpt|rtept|wpt)\b([^>]*)>"#, options: [.caseInsensitive])
        let latRegex = try NSRegularExpression(pattern: #"(?:^|\s)lat\s*=\s*["']([^"']+)["']"#)
        let lonRegex = try NSRegularExpression(pattern: #"(?:^|\s)lon\s*=\s*["']([^"']+)["']"#)

        func value(_ regex: NSRegularExpression, in attributes: String) -> Double? {
            let range = NSRange(attributes.startIndex..<attributes.endIndex, in: attributes)
            guard let match = regex.firstMatch(in: attributes, range: range),
                  let r = Range(match.range(at: 1), in: attributes) else { return nil }
            return Double(attributes[r].trimmingCharacters(in: .whitespaces))
        }

        var byKind: [String: [CLLocationCoordinate2D]] = [:]
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        element.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match,
                  let kindR = Range(match.range(at: 1), in: text),
                  let attrR = Range(match.range(at: 2), in: text) else { return }
            let attributes = String(text[attrR])
            guard let lat = value(latRegex, in: attributes),
                  let lon = value(lonRegex, in: attributes),
                  (-90...90).contains(lat), (-180...180).contains(lon) else { return }
            byKind[text[kindR].lowercased(), default: []].append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        return byKind["trkpt"] ?? byKind["rtept"] ?? byKind["wpt"] ?? []
    }

    static func export(_ coordinates: [CLLocationCoordinate2D], name: String = "Locus+ Route") -> String {
        var body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Locus+" xmlns="http://www.topografix.com/GPX/1/1">
          <trk>
            <name>\(name.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;"))</name>
            <trkseg>

        """
        for c in coordinates {
            body += String(format: "      <trkpt lat=\"%.6f\" lon=\"%.6f\"></trkpt>\n", c.latitude, c.longitude)
        }
        body += """
            </trkseg>
          </trk>
        </gpx>
        """
        return body
    }
}
