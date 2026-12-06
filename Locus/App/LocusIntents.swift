import AppIntents
import CoreLocation
import Foundation

// Siri / Shortcuts: "Teleport to <favorite> with Locus+", "Stop spoofing with Locus+".
// The intents open the app, because the location tunnel lives in the app process.

struct FavoritePlaceEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Favorite place")
    static var defaultQuery = FavoritePlaceQuery()

    var id: String
    var name: String
    var latitude: Double
    var longitude: Double

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }

    init(_ place: SavedPlace) {
        id = place.id
        name = place.name
        latitude = place.latitude
        longitude = place.longitude
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct FavoritePlaceQuery: EntityStringQuery {
    /// Read straight from storage so the query also works before the UI loads.
    private func favorites() -> [FavoritePlaceEntity] {
        SavedPlace.load(key: "locus.favorites").map(FavoritePlaceEntity.init)
    }

    func entities(for identifiers: [String]) async throws -> [FavoritePlaceEntity] {
        favorites().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [FavoritePlaceEntity] {
        favorites().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }

    func suggestedEntities() async throws -> [FavoritePlaceEntity] {
        favorites()
    }
}

struct TeleportToFavoriteIntent: AppIntent {
    static var title: LocalizedStringResource = "Teleport to Favorite"
    static var description = IntentDescription("Moves your GPS to one of your favorite places.")
    static var openAppWhenRun = true

    @Parameter(title: "Place")
    var place: FavoritePlaceEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Teleport to \(\.$place)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let session = AppServices.session
        session.teleport(to: place.coordinate, pairing: AppServices.pairing)
        if let error = session.lastError {
            return .result(dialog: "Couldn't teleport: \(error)")
        }
        return .result(dialog: "Teleported to \(place.name).")
    }
}

struct TeleportToCoordinatesIntent: AppIntent {
    static var title: LocalizedStringResource = "Teleport to Coordinates"
    static var description = IntentDescription("Moves your GPS to a latitude and longitude.")
    static var openAppWhenRun = true

    @Parameter(title: "Latitude")
    var latitude: Double

    @Parameter(title: "Longitude")
    var longitude: Double

    static var parameterSummary: some ParameterSummary {
        Summary("Teleport to \(\.$latitude), \(\.$longitude)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            return .result(dialog: "Those coordinates aren't valid.")
        }
        let session = AppServices.session
        session.teleport(
            to: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            pairing: AppServices.pairing
        )
        if let error = session.lastError {
            return .result(dialog: "Couldn't teleport: \(error)")
        }
        return .result(dialog: "Teleported.")
    }
}

struct StopSpoofingIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Spoofing"
    static var description = IntentDescription("Returns your GPS to your real location.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let session = AppServices.session
        guard session.simulated != nil else {
            return .result(dialog: "Not spoofing right now.")
        }
        session.stop(pairing: AppServices.pairing)
        if let error = session.lastError {
            return .result(dialog: "Couldn't stop: \(error)")
        }
        return .result(dialog: "Back to your real location.")
    }
}

struct LocusShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TeleportToFavoriteIntent(),
            phrases: [
                "Teleport with \(.applicationName)",
                "Teleport to \(\.$place) with \(.applicationName)",
            ],
            shortTitle: "Teleport",
            systemImageName: "mappin.and.ellipse"
        )
        AppShortcut(
            intent: StopSpoofingIntent(),
            phrases: [
                "Stop spoofing with \(.applicationName)",
                "Go back to my real location with \(.applicationName)",
            ],
            shortTitle: "Stop spoofing",
            systemImageName: "location.slash"
        )
    }
}
