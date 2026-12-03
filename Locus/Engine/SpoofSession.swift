import CoreLocation
import Foundation
import MapKit
import UIKit
import UserNotifications

enum TravelMode: String, CaseIterable, Identifiable {
    case walk, run, cycle, drive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .walk: return "Walk"
        case .run: return "Run"
        case .cycle: return "Cycle"
        case .drive: return "Drive"
        }
    }

    var icon: String {
        switch self {
        case .walk: return "figure.walk"
        case .run: return "figure.run"
        case .cycle: return "bicycle"
        case .drive: return "car.fill"
        }
    }

    /// Base meters per second before natural variation.
    var baseSpeed: CLLocationSpeed {
        switch self {
        case .walk: return 1.4
        case .run: return 3.3
        case .cycle: return 6.5
        case .drive: return 13.4
        }
    }

    var mkTransportType: MKDirectionsTransportType {
        switch self {
        // MapKit has no cycling directions. Car routes send bikes onto motorways,
        // so cycling uses footpath/street routing instead.
        case .walk, .run, .cycle: return .walking
        case .drive: return .automobile
        }
    }

    /// Rough travel time for `meters` at this mode's base speed.
    func estimatedDuration(for meters: CLLocationDistance) -> TimeInterval {
        meters / baseSpeed
    }
}

enum SpoofStatus: Equatable {
    case idle
    case connecting
    case active
    case reconnecting
    case dropped(String)

    var label: String {
        switch self {
        case .idle: return "Not Spoofing"
        case .connecting: return "Starting…"
        case .active: return "Spoofing"
        case .reconnecting: return "Reconnecting…"
        case .dropped: return "Interrupted"
        }
    }

    var isDropped: Bool {
        if case .dropped = self { return true }
        return false
    }
}

@MainActor
final class SpoofSession: ObservableObject {
    @Published var status: SpoofStatus = .idle
    @Published var pin: CLLocationCoordinate2D?
    @Published var simulated: CLLocationCoordinate2D?
    @Published var travelMode: TravelMode = .walk
    @Published var mapStyleIndex: Int = 0
    @Published var lastError: String?
    @Published var isBusy = false
    @Published var joystickActive = false
    @Published var isFollowingRoute = false
    /// 0...1 along the route currently being followed.
    @Published var routeProgress: Double = 0
    /// Current speed while following a route (km/h).
    @Published var routeSpeedKmh: Double = 0
    /// True while the simulated traffic is slowing or stopping the car.
    @Published var isInTraffic = false
    /// Random red lights and congestion while driving a route.
    @Published var simulateTraffic: Bool = true {
        didSet { UserDefaults.standard.set(simulateTraffic, forKey: trafficKey) }
    }

    @Published var favorites: [SavedPlace] = []
    @Published var recents: [SavedPlace] = []
    /// User-chosen speeds per travel mode, in km/h (missing = mode default).
    @Published private(set) var customSpeedsKmh: [String: Double] = [:]

    private var resendTimer: Timer?
    private var healthTimer: Timer?
    private var joystickTimer: Timer?
    private var routeTask: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var joystickVector: CGVector = .zero
    private let locationKeeper = BackgroundKeepAlive()

    private let favoritesKey = "locus.favorites"
    private let recentsKey = "locus.recents"
    private let speedsKey = "locus.speedsKmh"
    private let trafficKey = "locus.simulateTraffic"
    static let speedRangeKmh: ClosedRange<Double> = 1...1000

    init() {
        favorites = SavedPlace.load(key: favoritesKey)
        recents = SavedPlace.load(key: recentsKey)
        customSpeedsKmh = (UserDefaults.standard.dictionary(forKey: speedsKey) as? [String: Double]) ?? [:]
        simulateTraffic = UserDefaults.standard.object(forKey: trafficKey) as? Bool ?? true
    }

    // MARK: - Speed

    func defaultSpeedKmh(for mode: TravelMode) -> Double {
        (mode.baseSpeed * 3.6).rounded()
    }

    func speedKmh(for mode: TravelMode) -> Double {
        customSpeedsKmh[mode.rawValue] ?? defaultSpeedKmh(for: mode)
    }

    func setSpeedKmh(_ value: Double, for mode: TravelMode) {
        let clamped = min(max(value, Self.speedRangeKmh.lowerBound), Self.speedRangeKmh.upperBound)
        customSpeedsKmh[mode.rawValue] = clamped
        UserDefaults.standard.set(customSpeedsKmh, forKey: speedsKey)
    }

    func resetSpeed(for mode: TravelMode) {
        customSpeedsKmh.removeValue(forKey: mode.rawValue)
        UserDefaults.standard.set(customSpeedsKmh, forKey: speedsKey)
    }

    /// Speed of the selected mode in meters per second.
    var currentSpeed: CLLocationSpeed {
        speedKmh(for: travelMode) / 3.6
    }

    var isSpoofing: Bool {
        if case .active = status { return true }
        if case .reconnecting = status { return true }
        return false
    }

    func teleport(to coordinate: CLLocationCoordinate2D, pairing: PairingStore) {
        guard pairing.hasPairingFile else {
            lastError = "Import an RPPairing file in Settings first."
            return
        }
        // A manual teleport wins over a running route; otherwise the route
        // task keeps dragging the spoof back onto its path.
        stopRoute()
        pin = coordinate
        apply(coordinate, pairing: pairing, markRecent: true)
    }

    func stop(pairing: PairingStore) {
        stopRoute()
        stopJoystick()
        stopResend()
        stopHealth()
        isBusy = true
        let result = LocationEngine.clear()
        isBusy = false
        switch result {
        case .success:
            simulated = nil
            status = .idle
            endBackground()
            // Keep location updates running so the map puck / locate button
            // can return to the real GPS fix (not the leftover pin).
            locationKeeper.start()
        case .failure(let error):
            lastError = error.localizedDescription
            status = .dropped(error.localizedDescription)
            postDropNotification(error.localizedDescription)
        }
    }

    /// Best-known real device coordinate (not the teleport pin).
    var realCoordinate: CLLocationCoordinate2D? {
        locationKeeper.lastKnownCoordinate
    }

    /// Start lightweight GPS updates for the map puck / locate button.
    func startLocationUpdates() {
        locationKeeper.start()
    }

    func startJoystick(pairing: PairingStore) {
        guard pairing.hasPairingFile else {
            lastError = "Import an RPPairing file in Settings first."
            return
        }
        let start = simulated ?? pin ?? locationKeeper.lastKnownCoordinate
        guard let start else {
            lastError = "Drop a pin or teleport somewhere before using the joystick."
            return
        }
        stopRoute()
        if simulated == nil {
            apply(start, pairing: pairing, markRecent: false)
        }
        joystickActive = true
        joystickTimer?.invalidate()
        joystickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickJoystick(pairing: pairing)
            }
        }
    }

    func updateJoystick(vector: CGVector) {
        joystickVector = vector
    }

    func stopJoystick() {
        joystickActive = false
        joystickVector = .zero
        joystickTimer?.invalidate()
        joystickTimer = nil
    }

    func stopRoute() {
        routeTask?.cancel()
        routeTask = nil
        isFollowingRoute = false
        routeSpeedKmh = 0
        isInTraffic = false
    }

    /// Moves the spoof along `coordinates` like a real trip: it speeds up from a
    /// standstill, slows for bends, brakes before arriving and, when driving with
    /// traffic on, stops at random lights and crawls through congestion.
    ///
    /// Position is driven by distance travelled over real elapsed time, so the
    /// speed stays correct no matter how densely the path is sampled or how long
    /// each `LocationEngine.set` call takes. While the tunnel is dropped the route
    /// pauses instead of skipping ahead.
    /// `speed` overrides the travel mode's base speed (e.g. Apple's average speed
    /// for a driving route, so highways aren't crawled at city pace).
    func followRoute(
        _ coordinates: [CLLocationCoordinate2D],
        speed customSpeed: CLLocationSpeed? = nil,
        zones: [SpeedZone] = [],
        pairing: PairingStore
    ) {
        guard pairing.hasPairingFile else {
            lastError = "Import an RPPairing file in Settings first."
            return
        }
        let path = RouteBuilder.removingDuplicates(coordinates)
        let cumulative = RouteBuilder.cumulativeDistances(path)
        guard path.count >= 2, let total = cumulative.last, total > 1 else {
            lastError = "This route is too short to follow."
            return
        }

        stopRoute()
        stopJoystick()
        // Cruise priority: the user's own km/h for this mode, then Apple's
        // average speed for the chosen road (driving), then the mode's default.
        // Apple's average already includes bends and junctions, which are now
        // simulated separately, so cruise a bit above it.
        let userSetSpeed = customSpeedsKmh[travelMode.rawValue] != nil
        let fallbackCruise = userSetSpeed
            ? currentSpeed
            : (customSpeed.map { min(max($0 * 1.2, 1), 40) } ?? currentSpeed)
        // With real speed limits (TomTom) the limits set the pace; the user's
        // own km/h, if any, still acts as a ceiling.
        let hasLimits = zones.contains { $0.kind == .speedLimit }
        let cruise = hasLimits && !userSetSpeed ? 40 : fallbackCruise
        let dynamics = SpeedProfile.Dynamics.of(travelMode)
        // Allow the random ±15% drift above cruise without the profile clipping it.
        let profile = SpeedProfile(
            path: path,
            cumulative: cumulative,
            topSpeed: fallbackCruise * 1.15,
            zones: zones,
            limitCeiling: userSetSpeed ? currentSpeed * 1.15 : 40,
            dynamics: dynamics
        )
        let withTraffic = travelMode == .drive && simulateTraffic
        let liveTraffic = !zones.isEmpty

        apply(path[0], pairing: pairing, markRecent: true)
        guard case .active = status else { return }

        isFollowingRoute = true
        routeProgress = 0
        routeSpeedKmh = 0
        isInTraffic = false

        routeTask = Task { @MainActor [weak self] in
            let tick: TimeInterval = 0.5
            var travelled: CLLocationDistance = 0
            var segment = 0
            var speed: CLLocationSpeed = 0 // start from standstill
            var drift = 1.0
            var traffic = TrafficSimulator(cruise: fallbackCruise, randomSlowdowns: !liveTraffic)
            var lastTick = Date()

            while travelled < total {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }

                let now = Date()
                // Cap so a long suspension doesn't turn into a jump across town.
                let dt = min(now.timeIntervalSince(lastTick), 3)
                lastTick = now

                // Tunnel down: hold position; the health timer reconnects.
                if case .dropped = self.status { continue }

                // Ease toward a new random drift so pace wanders instead of jittering.
                drift += (Double.random(in: 0.85...1.15) - drift) * 0.1
                let bendLimit = profile.limit(at: travelled, segment: segment)
                let trafficFactor = withTraffic
                    ? traffic.factor(travelled: travelled, remaining: total - travelled, roadSpeed: bendLimit, dt: dt)
                    : 1
                let target = min(cruise * drift * trafficFactor, bendLimit)

                // Accelerate / brake at realistic rates instead of jumping.
                let previous = speed
                if target > speed {
                    speed = min(target, speed + dynamics.acceleration * dt)
                } else {
                    speed = max(target, speed - dynamics.braking * dt)
                }
                // Never exceed what the bend ahead allows (the profile already
                // leaves room to brake, so this only trims rounding).
                speed = min(speed, bendLimit)
                travelled = min(total, travelled + (previous + speed) / 2 * dt)

                while segment < path.count - 2, cumulative[segment + 1] < travelled {
                    segment += 1
                }
                let a = path[segment]
                let b = path[segment + 1]
                let length = cumulative[segment + 1] - cumulative[segment]
                let t = length > 0 ? min(1, max(0, (travelled - cumulative[segment]) / length)) : 1
                let coord = CLLocationCoordinate2D(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                )
                // Standing still: keep the spoof where it is (the resend timer
                // keeps it alive) instead of hammering the tunnel.
                if speed > 0.05 || travelled >= total {
                    self.apply(coord, pairing: pairing, markRecent: false)
                }
                self.routeProgress = travelled / total
                self.routeSpeedKmh = speed * 3.6
                self.isInTraffic = trafficFactor < 1
            }

            guard let self, !Task.isCancelled else { return }
            self.routeProgress = 1
            self.routeSpeedKmh = 0
            self.isInTraffic = false
            self.isFollowingRoute = false
            self.routeTask = nil
        }
    }

    func addFavorite(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = SavedPlace(
            name: trimmed.isEmpty ? Self.coordinateLabel(coordinate) : trimmed,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        // Don't let a generic star overwrite a named favorite for the same spot.
        if let existing = favorites.first(where: { $0.id == place.id }),
           Self.isGenericFavoriteName(place.name),
           !Self.isGenericFavoriteName(existing.name) {
            return
        }
        favorites.removeAll { $0.id == place.id }
        favorites.insert(place, at: 0)
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func renameFavorite(_ place: SavedPlace, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = favorites.firstIndex(where: { $0.id == place.id }) else { return }
        favorites[index].name = trimmed
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func removeFavorite(_ place: SavedPlace) {
        favorites.removeAll { $0.id == place.id }
        SavedPlace.save(favorites, key: favoritesKey)
    }

    func removeRecent(_ place: SavedPlace) {
        recents.removeAll { $0.id == place.id }
        SavedPlace.save(recents, key: recentsKey)
    }

    /// Best display name for starring the current pin (search title, matching recent, etc.).
    func suggestedFavoriteName(for coordinate: CLLocationCoordinate2D, fallback: String? = nil) -> String {
        if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let favorite = favorites.first(where: { $0.id == SavedPlace(name: "", latitude: coordinate.latitude, longitude: coordinate.longitude).id }),
           !Self.isGenericFavoriteName(favorite.name) {
            return favorite.name
        }
        if let recent = recents.first(where: {
            abs($0.latitude - coordinate.latitude) < 0.00015 && abs($0.longitude - coordinate.longitude) < 0.00015
        }), !Self.isGenericFavoriteName(recent.name) {
            return recent.name
        }
        return Self.coordinateLabel(coordinate)
    }

    private static func coordinateLabel(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
    }

    private static func isGenericFavoriteName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "Favorite" { return true }
        // Coordinate-looking labels from older teleports.
        let parts = trimmed.split(separator: ",")
        if parts.count == 2,
           Double(parts[0].trimmingCharacters(in: .whitespaces)) != nil,
           Double(parts[1].trimmingCharacters(in: .whitespaces)) != nil {
            return true
        }
        return false
    }

    private func apply(_ coordinate: CLLocationCoordinate2D, pairing: PairingStore, markRecent: Bool) {
        if status == .idle || status.isDropped {
            status = .connecting
        }
        isBusy = true
        let result = LocationEngine.set(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            pairingPath: pairing.pairingPath,
            deviceIP: TunnelConfig.targetIP
        )
        isBusy = false
        switch result {
        case .success:
            simulated = coordinate
            pin = coordinate
            status = .active
            lastError = nil
            beginBackground()
            locationKeeper.start()
            startResend(pairing: pairing)
            startHealth(pairing: pairing)
            if markRecent {
                pushRecent(coordinate)
            }
        case .failure(let error):
            lastError = error.localizedDescription
            if simulated != nil {
                status = .dropped(error.localizedDescription)
                postDropNotification(error.localizedDescription)
            } else {
                status = .idle
            }
        }
    }

    private func tickJoystick(pairing: PairingStore) {
        guard joystickActive, let current = simulated else { return }
        let magnitude = hypot(joystickVector.dx, joystickVector.dy)
        guard magnitude > 0.08 else { return }
        let nx = joystickVector.dx / magnitude
        let ny = -joystickVector.dy / magnitude
        let speed = currentSpeed * min(1.0, magnitude) * Double.random(in: 0.9...1.1)
        let dt = 0.25
        let meters = speed * dt
        let next = offset(coordinate: current, eastMeters: nx * meters, northMeters: ny * meters)
        apply(next, pairing: pairing, markRecent: false)
    }

    private func startResend(pairing: PairingStore) {
        resendTimer?.invalidate()
        resendTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let sim = self.simulated else { return }
                _ = LocationEngine.set(
                    latitude: sim.latitude,
                    longitude: sim.longitude,
                    pairingPath: pairing.pairingPath,
                    deviceIP: TunnelConfig.targetIP
                )
            }
        }
    }

    private func stopResend() {
        resendTimer?.invalidate()
        resendTimer = nil
    }

    private func startHealth(pairing: PairingStore) {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let sim = self.simulated else { return }
                if case .dropped = self.status {
                    self.status = .reconnecting
                    self.apply(sim, pairing: pairing, markRecent: false)
                } else if !LocationEngine.isSessionActive, self.isSpoofing {
                    self.status = .reconnecting
                    self.apply(sim, pairing: pairing, markRecent: false)
                }
            }
        }
    }

    private func stopHealth() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func pushRecent(_ coordinate: CLLocationCoordinate2D) {
        pushNamedRecent(
            name: Self.coordinateLabel(coordinate),
            coordinate: coordinate
        )
    }

    func pushNamedRecent(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = SavedPlace(
            name: trimmed.isEmpty ? Self.coordinateLabel(coordinate) : trimmed,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        recents.removeAll {
            abs($0.latitude - place.latitude) < 0.00015 && abs($0.longitude - place.longitude) < 0.00015
        }
        recents.insert(place, at: 0)
        if recents.count > 20 { recents = Array(recents.prefix(20)) }
        SavedPlace.save(recents, key: recentsKey)
    }

    private func beginBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            self?.endBackground()
        }
    }

    private func endBackground() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func postDropNotification(_ message: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "Locus spoof dropped"
        content.body = message
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func offset(coordinate: CLLocationCoordinate2D, eastMeters: Double, northMeters: Double) -> CLLocationCoordinate2D {
        let earth = 6378137.0
        let dLat = northMeters / earth * (180 / .pi)
        let dLon = eastMeters / (earth * cos(coordinate.latitude * .pi / 180)) * (180 / .pi)
        return CLLocationCoordinate2D(latitude: coordinate.latitude + dLat, longitude: coordinate.longitude + dLon)
    }
}
