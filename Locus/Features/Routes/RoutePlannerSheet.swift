import CoreLocation
import SwiftUI

/// A → B route card: From / To, travel mode, Apple's route options and one big
/// Start button. The route is (re)built automatically whenever From, To or the
/// mode changes, so there is no separate "Build" step. Drawing and GPX live
/// under "More".
struct RoutePlannerSheet: View {
    var fromTitle: String
    var fromIsDefault: Bool
    var toTitle: String?
    var isRouting: Bool
    /// Shown inside the sheet; the root alert can't appear over it.
    @Binding var message: String?
    var isCustomRoute: Bool
    var routeLength: CLLocationDistance
    var followSpeed: CLLocationSpeed?
    var routeOptions: [RouteBuilder.RouteOption]
    var selectedRouteID: UUID?
    /// e.g. TomTom live traffic summary.
    var routeNote: String?
    /// Stops between From and To (editable: wait time, remove).
    @Binding var stops: [RouteStop]
    /// Leave later (TomTom predicted traffic); nil = now.
    @Binding var departAt: Date?
    var canPlanDeparture: Bool

    var onPickFrom: () -> Void
    var onResetFrom: () -> Void
    var onPickTo: () -> Void
    var onAddStop: () -> Void
    var onSwap: () -> Void
    var onSelectRoute: (UUID) -> Void
    var onStart: () -> Void
    var onDraw: () -> Void
    var onImportGPX: () -> Void
    var onExportGPX: () -> Void
    var onClear: () -> Void
    var onSaveRoute: (String) -> Void
    var onLoadRoute: (SavedRoute) -> Void

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss
    @State private var showMore = false
    @State private var showSaved = false
    @State private var showSaveAlert = false
    @State private var saveName = ""

    static let maxStops = 8
    private static let waitChoices: [TimeInterval] = [0, 30, 60, 120, 300, 600, 1800]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if session.isFollowingRoute {
                        followingCard
                    } else {
                        endpointsCard
                        modePicker
                        trafficToggle
                        if canPlanDeparture && !isCustomRoute {
                            departureCard
                        }
                        if let message {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline)
                                .foregroundStyle(LocusTheme.statusWarn)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let routeNote {
                            Label(routeNote, systemImage: "car.rear.road.lane")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if routeOptions.count > 1 {
                            optionsList
                        }
                        startButton
                        if !session.savedRoutes.isEmpty {
                            savedSection
                        }
                    }
                    moreSection
                }
                .padding(16)
            }
            .navigationTitle("Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .alert("Save route", isPresented: $showSaveAlert) {
                TextField("Name", text: $saveName)
                Button("Save") {
                    onSaveRoute(saveName)
                    saveName = ""
                }
                Button("Cancel", role: .cancel) { saveName = "" }
            } message: {
                Text(isCustomRoute
                     ? "The exact path is kept."
                     : "From, stops and To are kept; traffic is checked again each time you load it.")
            }
        }
    }

    // MARK: - From / To

    private var endpointsCard: some View {
        HStack(spacing: 8) {
            VStack(spacing: 0) {
                endpointRow(
                    dot: .green,
                    label: "From",
                    value: fromTitle,
                    isPlaceholder: false,
                    action: onPickFrom,
                    trailing: fromIsDefault ? nil : AnyView(
                        Button(action: onResetFrom) {
                            Image(systemName: "location.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Start from current location")
                    )
                )
                ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                    Divider().padding(.leading, 28)
                    stopRow(index: index, stop: stop)
                }
                Divider().padding(.leading, 28)
                endpointRow(
                    dot: .red,
                    label: "To",
                    value: toTitle ?? "Tap to choose on map",
                    isPlaceholder: toTitle == nil,
                    action: onPickTo,
                    trailing: nil
                )
            }
            Button(action: onSwap) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.bordered)
            .clipShape(Circle())
            .disabled(toTitle == nil)
            .accessibilityLabel("Swap from and to")
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            if !isCustomRoute && stops.count < Self.maxStops {
                Button(action: onAddStop) {
                    Label("Add stop", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .foregroundStyle(LocusTheme.accent)
                .background(.thinMaterial, in: Capsule())
                .offset(x: -8, y: 14)
            }
        }
        .padding(.bottom, isCustomRoute ? 0 : 12)
    }

    private func stopRow(index: Int, stop: RouteStop) -> some View {
        HStack(spacing: 12) {
            Text("\(index + 1)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 14, height: 14)
                .background(Circle().fill(.orange))
            VStack(alignment: .leading, spacing: 1) {
                Text("Stop \(index + 1)").font(.caption).foregroundStyle(.secondary)
                Text(stop.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                ForEach(Self.waitChoices, id: \.self) { wait in
                    Button(waitLabel(wait)) {
                        if let i = stops.firstIndex(where: { $0.id == stop.id }) {
                            stops[i].wait = wait
                        }
                    }
                }
            } label: {
                Label(waitLabel(stop.wait), systemImage: "hourglass")
                    .font(.caption.weight(.semibold))
            }
            Button {
                stops.removeAll { $0.id == stop.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove stop \(index + 1)")
        }
        .padding(.vertical, 8)
    }

    private func waitLabel(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<1: return "No wait"
        case ..<60: return "\(Int(seconds)) s"
        default: return "\(Int(seconds / 60)) min"
        }
    }

    // MARK: - Departure

    private var departureCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { departAt != nil },
                set: { departAt = $0 ? Self.defaultDeparture() : nil }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Leave later").font(.subheadline.weight(.semibold))
                    Text("Use TomTom's predicted traffic for that time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(LocusTheme.accent)
            if let departAt {
                DatePicker(
                    "Departure",
                    selection: Binding(get: { departAt }, set: { self.departAt = $0 }),
                    in: Date()...,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .font(.subheadline)
            }
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Next round half hour, at least 30 min from now.
    private static func defaultDeparture() -> Date {
        let soon = Date().addingTimeInterval(30 * 60)
        let minutes = Calendar.current.component(.minute, from: soon)
        let rounded = Calendar.current.date(byAdding: .minute, value: (30 - minutes % 30) % 30, to: soon) ?? soon
        return Calendar.current.date(bySetting: .second, value: 0, of: rounded) ?? rounded
    }

    private func endpointRow(
        dot: Color,
        label: String,
        value: String,
        isPlaceholder: Bool,
        action: @escaping () -> Void,
        trailing: AnyView?
    ) -> some View {
        HStack(spacing: 12) {
            Circle().fill(dot).frame(width: 12, height: 12)
            Button(action: action) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    Text(value)
                        .font(.body.weight(isPlaceholder ? .regular : .semibold))
                        .foregroundStyle(isPlaceholder ? LocusTheme.accent : .primary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let trailing { trailing }
        }
        .padding(.vertical, 8)
    }

    // MARK: - Mode

    private var modePicker: some View {
        Picker("Mode", selection: $session.travelMode) {
            ForEach(TravelMode.allCases) { mode in
                Image(systemName: mode.icon).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var trafficToggle: some View {
        Toggle(isOn: $session.simulateTraffic) {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.travelMode == .drive ? "Traffic" : "Traffic lights")
                    .font(.subheadline.weight(.semibold))
                Text(trafficDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(LocusTheme.accent)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var trafficDescription: String {
        guard session.travelMode == .drive else {
            return "Wait at real traffic lights (OpenStreetMap) when they're red."
        }
        return TomTomRouting.isConfigured
            ? "Real traffic lights (OpenStreetMap), live jams and speed limits (TomTom). Bends are always taken slower."
            : "Real traffic lights (OpenStreetMap) and random slow traffic. Add a TomTom key in Settings for live jams. Bends are always taken slower."
    }

    // MARK: - Apple's options

    private var optionsList: some View {
        VStack(spacing: 8) {
            ForEach(routeOptions) { option in
                let selected = option.id == selectedRouteID
                Button {
                    onSelectRoute(option.id)
                } label: {
                    HStack {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? LocusTheme.accent : .secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.name.isEmpty ? "Route" : "via \(option.name)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(formatDistance(option.distance)) · \(formatDuration(option.expectedTravelTime))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(selected ? LocusTheme.accent : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Start / following

    private var startButton: some View {
        Button(action: onStart) {
            HStack {
                if isRouting {
                    ProgressView().tint(.white)
                    Text("Finding route…")
                } else {
                    Image(systemName: "play.fill")
                    Text("Start")
                    if routeLength > 0 {
                        Text("· \(formatDistance(routeLength)) · \(formatDuration(routeLength / (followSpeed ?? session.currentSpeed)))")
                            .fontWeight(.regular)
                    }
                }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isRouting || routeLength <= 0 || !pairing.hasPairingFile)
    }

    private var followingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: session.travelMode.icon)
                Text(phaseTitle).font(.headline)
                Spacer()
                Text("\(Int(session.routeProgress * 100))%")
                    .font(.headline.monospacedDigit())
            }
            ProgressView(value: session.routeProgress)
            HStack(spacing: 6) {
                Image(systemName: "speedometer")
                Text("\(Int(session.routeSpeedKmh.rounded())) km/h")
                    .monospacedDigit()
                Spacer()
                Text("\(formatDistance(session.routeRemaining)) left")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.semibold))

            HStack {
                Text("Max \(Int(session.routeMaxKmh)) km/h")
                    .font(.subheadline.monospacedDigit())
                Spacer()
                Button {
                    session.adjustRouteMaxSpeed(by: -10)
                } label: {
                    Image(systemName: "minus").frame(width: 28, height: 22)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("10 km/h slower")
                Button {
                    session.adjustRouteMaxSpeed(by: 10)
                } label: {
                    Image(systemName: "plus").frame(width: 28, height: 22)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("10 km/h faster")
            }

            if session.simulateTraffic {
                Group {
                    if let lights = session.routeLightCount {
                        Label("\(lights) traffic light\(lights == 1 ? "" : "s") on this route", systemImage: "light.beacon.max")
                    } else {
                        Label("Looking up traffic lights…", systemImage: "light.beacon.max")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    session.isRoutePaused ? session.resumeRoute() : session.pauseRoute()
                } label: {
                    Label(session.isRoutePaused ? "Resume" : "Pause",
                          systemImage: session.isRoutePaused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Button(role: .destructive) {
                    session.stopRoute()
                } label: {
                    Label("Stop here", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var phaseTitle: String {
        switch session.routePhase {
        case .driving: return "On the way"
        case .traffic: return "Slow traffic"
        case .redLight: return "Red light"
        case .waiting: return "Waiting at stop"
        case .paused: return "Paused"
        }
    }

    // MARK: - Saved routes

    private var savedSection: some View {
        DisclosureGroup(isExpanded: $showSaved) {
            VStack(spacing: 0) {
                ForEach(session.savedRoutes) { route in
                    HStack(spacing: 12) {
                        Button {
                            onLoadRoute(route)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: route.travelMode.icon)
                                    .frame(width: 24)
                                    .foregroundStyle(LocusTheme.accent)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(route.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(savedSubtitle(route))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            session.deleteRoute(route)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(LocusTheme.danger)
                        .accessibilityLabel("Delete \(route.name)")
                    }
                    .padding(.vertical, 8)
                }
            }
            .padding(.top, 4)
        } label: {
            Text("Saved routes (\(session.savedRoutes.count))").font(.subheadline.weight(.semibold))
        }
    }

    private func savedSubtitle(_ route: SavedRoute) -> String {
        if route.path != nil { return "Drawn / imported path" }
        let to = route.end?.name ?? "—"
        let stops = route.stops.isEmpty ? "" : " · \(route.stops.count) stop\(route.stops.count == 1 ? "" : "s")"
        return "to \(to)\(stops)"
    }

    // MARK: - More

    private var moreSection: some View {
        DisclosureGroup(isExpanded: $showMore) {
            VStack(alignment: .leading, spacing: 4) {
                if isCustomRoute {
                    Text("Using a drawn / imported path.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                moreButton("Save this route", icon: "bookmark", action: { showSaveAlert = true })
                    .disabled(routeLength <= 0)
                moreButton("Draw a path on the map", icon: "pencil.tip", action: onDraw)
                moreButton("Import GPX", icon: "square.and.arrow.down", action: onImportGPX)
                moreButton("Export GPX", icon: "square.and.arrow.up", action: onExportGPX)
                    .disabled(routeLength <= 0)
                moreButton("Clear route", icon: "trash", role: .destructive, action: onClear)
                    .disabled(routeLength <= 0 && toTitle == nil)
            }
            .padding(.top, 6)
        } label: {
            Text("More").font(.subheadline.weight(.semibold))
        }
        .disabled(session.isFollowingRoute)
    }

    private func moreButton(
        _ title: String,
        icon: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? LocusTheme.danger : LocusTheme.accent)
    }

    // MARK: - Formatting

    private func formatDistance(_ meters: CLLocationDistance) -> String {
        Measurement(value: max(0, meters), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(60, seconds))
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, fractionalPart: .hide))
    }
}
