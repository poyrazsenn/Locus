import CoreLocation
import Foundation

/// A stop added between From and To, with how long to wait there.
struct RouteStop: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    /// Seconds to wait at this stop before driving on.
    var wait: TimeInterval = 60

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(name: String, coordinate: CLLocationCoordinate2D, wait: TimeInterval = 60) {
        self.name = name
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.wait = wait
    }
}

/// A route the user kept: road routes store their points (From / stops / To)
/// and are re-routed with fresh traffic when loaded; drawn or GPX routes store
/// the exact path.
struct SavedRoute: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var mode: String
    /// nil = start from wherever the spoof / phone is.
    var start: SavedPlace?
    var end: SavedPlace?
    var stops: [RouteStop] = []
    /// Exact path for drawn / imported routes (lat, lon pairs).
    var path: [[Double]]?
    var created = Date()

    var travelMode: TravelMode { TravelMode(rawValue: mode) ?? .drive }

    var pathCoordinates: [CLLocationCoordinate2D]? {
        path?.compactMap { $0.count == 2 ? CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) : nil }
    }

    static let defaultsKey = "locus.savedRoutes"

    static func loadAll() -> [SavedRoute] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let routes = try? JSONDecoder().decode([SavedRoute].self, from: data) else { return [] }
        return routes
    }

    static func saveAll(_ routes: [SavedRoute]) {
        if let data = try? JSONEncoder().encode(routes) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
