import MapKit
import SwiftUI

private enum RoutePickTarget {
    case start, end, stop
}

struct MapHomeView: View {
    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore

    @StateObject private var search = PlaceSearchCompleter()
    @State private var position: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var routeStart: CLLocationCoordinate2D?
    @State private var routeEnd: CLLocationCoordinate2D?
    @State private var routeCoords: [CLLocationCoordinate2D] = []
    @State private var isRouting = false
    @State private var showRouteSheet = false
    @State private var showGPXImporter = false
    @State private var drawnPath: [CLLocationCoordinate2D] = []
    @State private var drawMode = false
    @State private var routeMessage: String?
    @State private var routePickTarget: RoutePickTarget?
    @State private var routeBuildTask: Task<Void, Never>?
    /// Apple's alternatives for the last road route; empty for drawn/GPX routes.
    @State private var routeOptions: [RouteBuilder.RouteOption] = []
    @State private var selectedRouteID: UUID?
    /// True when the route came from drawing or GPX; From/To edits replace it.
    @State private var customRoute = false
    @State private var routeStartName: String?
    @State private var routeEndName: String?
    /// Stops between From and To, in order.
    @State private var routeStops: [RouteStop] = []
    /// Plan with the traffic expected at this time (TomTom); nil = now.
    @State private var departAt: Date?
    @State private var pinSelected = false
    @State private var isDraggingPin = false
    @State private var suppressNextMapTap = false
    /// Set when the pin comes from search / a named place so starring keeps the title.
    @State private var pinPlaceName: String?

    private var mapStyle: MapStyle {
        switch session.mapStyleIndex {
        case 1: return .hybrid(elevation: .realistic)
        case 2: return .imagery(elevation: .realistic)
        default: return .standard(elevation: .realistic)
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Keep Map inside the safe layout bounds so MapProxy.convert matches
            // finger position. Ignoring the safe area makes the tiles full-bleed but
            // shifts convert() upward by ~status-bar height.
            MapReader { proxy in
                Map(position: $position) {
                    UserAnnotation()

                    if let pin = session.pin {
                        Annotation("", coordinate: pin, anchor: .bottom) {
                            MapDropPin(
                                selected: pinSelected,
                                isDragging: isDraggingPin,
                                onSelect: {
                                    searchFocused = false
                                    suppressNextMapTap = true
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                        pinSelected.toggle()
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                        suppressNextMapTap = false
                                    }
                                },
                                onRemove: {
                                    suppressNextMapTap = true
                                    withAnimation {
                                        session.pin = nil
                                        pinSelected = false
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                        suppressNextMapTap = false
                                    }
                                },
                                onDragBegan: {
                                    searchFocused = false
                                    suppressNextMapTap = true
                                    pinSelected = false
                                    isDraggingPin = true
                                },
                                onDragMoved: { globalPoint in
                                    if let coord = proxy.convert(globalPoint, from: .global) {
                                        session.pin = coord
                                    }
                                },
                                onDragEnded: {
                                    isDraggingPin = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        suppressNextMapTap = false
                                    }
                                }
                            )
                        }
                    }
                    if let sim = session.simulated {
                        Annotation("Spoof", coordinate: sim) {
                            ZStack {
                                Circle().fill(LocusTheme.accent.opacity(0.25)).frame(width: 44, height: 44)
                                Circle().fill(LocusTheme.accent).frame(width: 14, height: 14)
                                    .overlay(Circle().stroke(.white, lineWidth: 2))
                            }
                        }
                    }
                    ForEach(routeOptions.filter { $0.id != selectedRouteID }) { option in
                        MapPolyline(coordinates: option.coordinates)
                            .stroke(Color.gray.opacity(0.7), lineWidth: 4)
                    }
                    if routeCoords.count > 1 {
                        MapPolyline(coordinates: routeCoords)
                            .stroke(LocusTheme.accent, lineWidth: 5)
                    }
                    if let routeStart {
                        Marker("Start", systemImage: "flag.fill", coordinate: routeStart)
                            .tint(.green)
                    }
                    if let routeEnd {
                        Marker("End", systemImage: "flag.checkered", coordinate: routeEnd)
                            .tint(.red)
                    }
                    ForEach(Array(routeStops.enumerated()), id: \.element.id) { index, stop in
                        Marker("Stop \(index + 1)", monogram: Text("\(index + 1)"), coordinate: stop.coordinate)
                            .tint(.orange)
                    }
                    if drawnPath.count > 1 {
                        MapPolyline(coordinates: drawnPath)
                            .stroke(LocusTheme.accentSecondary, style: StrokeStyle(lineWidth: 4, dash: [6, 4]))
                    }
                }
                .mapStyle(mapStyle)
                .mapControlVisibility(.hidden)
                .onTapGesture { point in
                    searchFocused = false
                    guard !suppressNextMapTap, !isDraggingPin else { return }
                    pinSelected = false
                    placePin(at: point, proxy: proxy)
                }
            }
            .background(Color.black.ignoresSafeArea())

            topChrome
        }
        .onAppear {
            session.startLocationUpdates()
        }
        .onChange(of: session.pin?.latitude) { _, newValue in
            if newValue == nil { pinSelected = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .locusImportGPX)) { note in
            guard let url = note.object as? URL else { return }
            importGPX(url)
        }
        .sheet(isPresented: $showRouteSheet) {
            RoutePlannerSheet(
                fromTitle: routeStart == nil
                    ? (session.simulated != nil ? "Current spoof location" : "My location")
                    : (routeStartName ?? coordText(routeStart!)),
                fromIsDefault: routeStart == nil,
                toTitle: toTitle,
                isRouting: isRouting,
                message: $routeMessage,
                isCustomRoute: customRoute,
                routeLength: RouteBuilder.length(of: routeCoords),
                followSpeed: followSpeed,
                routeOptions: routeOptions,
                selectedRouteID: selectedRouteID,
                routeNote: routeNote,
                stops: $routeStops,
                departAt: $departAt,
                canPlanDeparture: session.travelMode == .drive && TomTomRouting.isConfigured,
                onPickFrom: { beginPicking(.start) },
                onResetFrom: {
                    routeStart = nil
                    routeStartName = nil
                    customRoute = false
                },
                onPickTo: { beginPicking(.end) },
                onAddStop: { beginPicking(.stop) },
                onSwap: swapEndpoints,
                onSelectRoute: selectRoute,
                onStart: playRoute,
                onDraw: beginDrawing,
                onImportGPX: { showGPXImporter = true },
                onExportGPX: exportGPX,
                onClear: clearRoute,
                onSaveRoute: saveCurrentRoute,
                onLoadRoute: loadSavedRoute
            )
            // Re-route automatically whenever From, To or the mode changes.
            .task(id: routeKey) {
                autoBuildRoute()
            }
            // Lives inside the sheet: MapHomeView can't present a file picker
            // while it is already presenting this sheet.
            .fileImporter(isPresented: $showGPXImporter, allowedContentTypes: [.xml, .data], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    importGPX(url)
                }
            }
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
    }

    private func placePin(at point: CGPoint, proxy: MapProxy) {
        guard let coord = proxy.convert(point, from: .local) else { return }
        if let target = routePickTarget {
            switch target {
            case .start:
                routeStart = coord
                routeStartName = nil
            case .end:
                routeEnd = coord
                routeEndName = nil
            case .stop:
                let stop = RouteStop(name: coordText(coord), coordinate: coord)
                routeStops.append(stop)
                lookUpStopName(for: stop)
            }
            customRoute = false
            routePickTarget = nil
            routeMessage = nil
            showRouteSheet = true
            if target != .stop {
                lookUpName(for: coord, target: target)
            }
            return
        }
        if drawMode {
            drawnPath.append(coord)
        } else {
            session.pin = coord
            pinPlaceName = nil
            pinSelected = false
        }
    }

    private var topChrome: some View {
        VStack(spacing: 10) {
            StatusBarView()

            searchBar

            if !searchText.isEmpty && !search.results.isEmpty {
                searchResults
            }

            if let target = routePickTarget {
                pickBanner(target)
            } else if drawMode {
                drawBanner
            } else if session.isFollowingRoute {
                routeProgressBanner
            }

            HStack(alignment: .center, spacing: 10) {
                mapChromeButtons
                Spacer(minLength: 0)
                locateButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 2)
        .safeAreaPadding(.top, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search places", text: $searchText)
                .textInputAutocapitalization(.words)
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit {
                    searchFocused = false
                }
                .onChange(of: searchText) { _, value in
                    search.query = value
                }
            if searchFocused || !searchText.isEmpty {
                Button {
                    searchText = ""
                    search.query = ""
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear and dismiss keyboard")
            }
            if searchFocused {
                Button("Done") {
                    searchFocused = false
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(LocusTheme.accent)
            }
        }
        .padding(12)
        .locusGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(search.results.prefix(5), id: \.self) { item in
                Button {
                    select(completion: item)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        if !item.subtitle.isEmpty {
                            Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().opacity(0.3)
            }
        }
        .locusGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func pickBanner(_ target: RoutePickTarget) -> some View {
        HStack(spacing: 10) {
            Image(systemName: target == .stop ? "mappin.circle.fill" : "flag.fill")
                .foregroundStyle(target == .start ? Color.green : target == .end ? Color.red : Color.orange)
            Text(target == .stop
                 ? "Tap the map to add a stop"
                 : "Tap the map to set the route \(target == .start ? "start" : "end")")
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
            Button("Cancel") {
                routePickTarget = nil
                showRouteSheet = true
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(LocusTheme.accent)
        }
        .padding(12)
        .locusGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var drawBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.tip")
                .foregroundStyle(LocusTheme.accentSecondary)
            Text(drawnPath.isEmpty ? "Tap points along your path" : "\(drawnPath.count) points")
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
            if !drawnPath.isEmpty {
                Button {
                    drawnPath.removeLast()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Undo last point")
            }
            Button("Cancel") {
                drawMode = false
                drawnPath.removeAll()
                showRouteSheet = true
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Button("Done") {
                finishDrawing()
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(LocusTheme.accent)
            .disabled(drawnPath.count < 2)
        }
        .font(.subheadline)
        .padding(12)
        .locusGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var routeProgressBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: routePhaseIcon)
                .foregroundStyle(routePhaseColor)
            ProgressView(value: session.routeProgress)
            Text("\(Int(session.routeSpeedKmh.rounded())) km/h")
                .font(.caption.monospacedDigit())
                .foregroundStyle(routePhaseColor)
            Text("\(Int(session.routeProgress * 100))%")
                .font(.caption.monospacedDigit())
            Button {
                session.isRoutePaused ? session.resumeRoute() : session.pauseRoute()
            } label: {
                Image(systemName: session.isRoutePaused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isRoutePaused ? "Resume route" : "Pause route")
            Button {
                session.stopRoute()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(LocusTheme.danger)
            .accessibilityLabel("Stop route")
        }
        .padding(12)
        .locusGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var routePhaseIcon: String {
        switch session.routePhase {
        case .driving: return session.travelMode.icon
        case .traffic: return "car.2.fill"
        case .redLight: return "light.beacon.max.fill"
        case .waiting: return "mappin.circle.fill"
        case .paused: return "pause.circle.fill"
        }
    }

    private var routePhaseColor: Color {
        switch session.routePhase {
        case .driving: return .primary
        case .traffic, .waiting, .paused: return LocusTheme.statusWarn
        case .redLight: return LocusTheme.statusBad
        }
    }

    private var mapChromeButtons: some View {
        HStack(spacing: 4) {
            chromeIconButton("square.3.layers.3d") {
                session.mapStyleIndex = (session.mapStyleIndex + 1) % 3
            }
            chromeIconButton("point.topleft.down.to.point.bottomright.curvepath") {
                routePickTarget = nil
                drawMode = false
                drawnPath.removeAll()
                showRouteSheet = true
            }

            if session.pin != nil {
                chromeIconButton("star.circle") {
                    if let pin = session.pin {
                        let name = session.suggestedFavoriteName(for: pin, fallback: pinPlaceName)
                        session.addFavorite(name: name, coordinate: pin)
                    }
                }
            }
        }
        .padding(6)
        .locusGlass(.clear, in: Capsule())
        .contentShape(Capsule())
    }

    private var locateButton: some View {
        Button {
            searchFocused = false
            goToCurrentLocation()
        } label: {
            Image(systemName: "location.fill")
                .font(.body.weight(.semibold))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .locusGlass(.interactive, in: Circle())
        .foregroundStyle(.primary)
        .contentShape(Circle())
        .accessibilityLabel("Current location")
    }

    /// Centers on the spoofed fix while spoofing, otherwise the real GPS —
    /// never the leftover teleport pin (`.automatic` would frame that marker).
    private func goToCurrentLocation() {
        let meters: CLLocationDistance = 900
        withAnimation(.easeInOut(duration: 0.35)) {
            if session.isSpoofing, let sim = session.simulated {
                position = .region(MKCoordinateRegion(
                    center: sim,
                    latitudinalMeters: meters,
                    longitudinalMeters: meters
                ))
            } else if let real = session.realCoordinate {
                position = .region(MKCoordinateRegion(
                    center: real,
                    latitudinalMeters: meters,
                    longitudinalMeters: meters
                ))
            } else {
                position = .userLocation(
                    followsHeading: false,
                    fallback: .region(MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.0090),
                        latitudinalMeters: 2000,
                        longitudinalMeters: 2000
                    ))
                )
            }
        }
    }

    private func chromeIconButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private func select(completion: MKLocalSearchCompletion) {
        Task {
            let request = MKLocalSearch.Request(completion: completion)
            if let response = try? await MKLocalSearch(request: request).start(),
               let item = response.mapItems.first {
                let coord = item.placemark.coordinate
                let title = item.name ?? completion.title
                await MainActor.run {
                    session.pin = coord
                    pinPlaceName = title
                    position = .region(MKCoordinateRegion(center: coord, latitudinalMeters: 1200, longitudinalMeters: 1200))
                    searchText = ""
                    search.query = ""
                    searchFocused = false
                    session.addFavorite(name: title, coordinate: coord)
                    session.pushNamedRecent(name: title, coordinate: coord)
                }
            }
        }
    }

    private func beginPicking(_ target: RoutePickTarget) {
        drawMode = false
        routePickTarget = target
        showRouteSheet = false
    }

    /// Resolved destination: explicit "To" point, else the dropped pin.
    private var routeDestination: CLLocationCoordinate2D? {
        routeEnd ?? session.pin
    }

    private var toTitle: String? {
        if let routeEnd { return routeEndName ?? coordText(routeEnd) }
        guard session.pin != nil else { return nil }
        return pinPlaceName ?? "Dropped pin"
    }

    /// Identity of the A → B request. "Current location" is a fixed token, not
    /// coordinates, so a moving spoof doesn't trigger endless re-routing.
    private var routeKey: String {
        let from = routeStart.map(coordText) ?? "here"
        let to = routeDestination.map(coordText) ?? "none"
        let stops = routeStops.map { coordText($0.coordinate) }.joined(separator: ";")
        let depart = departAt.map { String(Int($0.timeIntervalSince1970 / 60)) } ?? "now"
        return "\(from)|\(stops)|\(to)|\(session.travelMode.rawValue)|\(customRoute)|\(depart)"
    }

    private func autoBuildRoute() {
        guard !customRoute, !session.isFollowingRoute else { return }
        guard let end = routeDestination else {
            routeBuildTask?.cancel()
            isRouting = false
            routeOptions = []
            selectedRouteID = nil
            routeCoords = []
            return
        }
        guard let start = routeStart ?? session.simulated ?? session.realCoordinate else {
            routeMessage = "Your location isn't available yet. Tap From to choose a start point."
            return
        }
        let mode = session.travelMode
        let points = [start] + routeStops.map(\.coordinate) + [end]
        let depart = departAt
        routeBuildTask?.cancel()
        routeMessage = nil
        isRouting = true
        routeBuildTask = Task { @MainActor in
            do {
                var options: [RouteBuilder.RouteOption] = []
                var note: String?
                // Driving with a TomTom key: live traffic + speed limits.
                if mode == .drive, let key = TomTomRouting.apiKey,
                   RouteBuilder.length(of: points) > 5 {
                    do {
                        options = [try await TomTomRouting.route(through: points, departAt: depart, key: key)]
                    } catch {
                        guard !Task.isCancelled else { return }
                        note = "\(error.localizedDescription) Using Apple Maps without live traffic."
                    }
                }
                if options.isEmpty {
                    options = try await RouteBuilder.roadRoutes(through: points, mode: mode)
                }
                guard !Task.isCancelled else { return }
                routeOptions = options
                selectRoute(options[0].id)
                routeMessage = note
            } catch is CancellationError {
                // Superseded by a newer request.
            } catch RouteBuilder.RouteError.samePlace {
                // Already there: nothing to route, no need to nag.
                routeOptions = []
                selectedRouteID = nil
                routeCoords = []
            } catch {
                routeMessage = error.localizedDescription
            }
            if !Task.isCancelled { isRouting = false }
        }
    }

    private func swapEndpoints() {
        guard let destination = routeDestination else { return }
        let newEnd = routeStart ?? session.simulated ?? session.realCoordinate
        let newEndName = routeStart == nil ? nil : routeStartName
        routeStart = destination
        routeStartName = routeEnd == nil ? pinPlaceName : routeEndName
        routeEnd = newEnd
        routeEndName = newEndName
        routeStops.reverse()
        customRoute = false
    }

    private func beginDrawing() {
        routePickTarget = nil
        drawnPath.removeAll()
        drawMode = true
        showRouteSheet = false
    }

    /// Snaps the drawn path to roads; falls back to straight lines if Apple
    /// can't route it (too many points, off-road taps).
    private func finishDrawing() {
        let points = drawnPath
        guard points.count >= 2 else { return }
        let mode = session.travelMode
        drawMode = false
        drawnPath.removeAll()
        customRoute = true
        routeBuildTask?.cancel()
        routeMessage = nil
        isRouting = true
        showRouteSheet = true
        routeBuildTask = Task { @MainActor in
            do {
                let coords = try await RouteBuilder.roadRoute(through: points, mode: mode)
                guard !Task.isCancelled else { return }
                setRoute(coords)
            } catch is CancellationError {
                return
            } catch {
                setRoute(points)
                routeMessage = "Couldn't snap to roads, using straight lines."
            }
            isRouting = false
        }
    }

    private func lookUpName(for coordinate: CLLocationCoordinate2D, target: RoutePickTarget) {
        Task { @MainActor in
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first else { return }
            let name = [placemark.name, placemark.locality]
                .compactMap { $0 }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: ", ")
            guard !name.isEmpty else { return }
            switch target {
            case .start where routeStart.map(coordText) == coordText(coordinate):
                routeStartName = name
            case .end where routeEnd.map(coordText) == coordText(coordinate):
                routeEndName = name
            default:
                break
            }
        }
    }

    private func lookUpStopName(for stop: RouteStop) {
        Task { @MainActor in
            let location = CLLocation(latitude: stop.latitude, longitude: stop.longitude)
            guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first,
                  let name = placemark.name ?? placemark.locality,
                  let index = routeStops.firstIndex(where: { $0.id == stop.id }) else { return }
            routeStops[index].name = name
        }
    }

    private func coordText(_ c: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", c.latitude, c.longitude)
    }

    private func selectRoute(_ id: UUID) {
        guard let option = routeOptions.first(where: { $0.id == id }) else { return }
        selectedRouteID = id
        routeCoords = option.coordinates
        frame(routeOptions.flatMap(\.coordinates))
    }

    /// Live-traffic summary for a TomTom route, shown in the route card.
    private var routeNote: String? {
        guard !customRoute,
              let option = routeOptions.first(where: { $0.id == selectedRouteID }),
              !option.speedZones.isEmpty || option.trafficDelay > 0 else { return nil }
        let jams = option.speedZones.filter { $0.kind == .traffic }.count
        let delayMinutes = Int((option.trafficDelay / 60).rounded())
        if jams == 0 && delayMinutes == 0 { return "Live traffic: roads are clear · following speed limits" }
        return "Live traffic: \(jams) slow section\(jams == 1 ? "" : "s") · +\(delayMinutes) min"
    }

    /// Driving follows Apple's average speed for the chosen road (faster on main
    /// roads); other modes keep their own pace.
    private var followSpeed: CLLocationSpeed? {
        guard session.travelMode == .drive,
              session.customSpeedsKmh[TravelMode.drive.rawValue] == nil,
              let option = routeOptions.first(where: { $0.id == selectedRouteID }),
              option.averageSpeed > 0 else { return nil }
        return option.averageSpeed
    }

    private func setRoute(_ coords: [CLLocationCoordinate2D]) {
        routeOptions = []
        selectedRouteID = nil
        routeCoords = coords
        frame(coords)
    }

    private func clearRoute() {
        routeBuildTask?.cancel()
        isRouting = false
        session.stopRoute()
        routeCoords.removeAll()
        routeOptions = []
        selectedRouteID = nil
        routeStart = nil
        routeEnd = nil
        routeStartName = nil
        routeEndName = nil
        routeStops = []
        departAt = nil
        customRoute = false
        routeMessage = nil
    }

    /// Fits the camera to a route so the user sees what will be followed.
    private func frame(_ coords: [CLLocationCoordinate2D]) {
        guard coords.count > 1 else { return }
        let rect = MKPolyline(coordinates: coords, count: coords.count).boundingMapRect
        let pad = max(rect.width, rect.height) * 0.2 + 500
        withAnimation(.easeInOut(duration: 0.35)) {
            position = .rect(rect.insetBy(dx: -pad, dy: -pad))
        }
    }

    private func playRoute() {
        // Drawn paths become the route via "Snap" / "Use as straight lines" first,
        // so Follow always plays exactly the blue line shown on the map.
        let path = routeCoords
        guard path.count >= 2 else {
            routeMessage = "Choose where to go first."
            return
        }
        // The spoof moves the pin while following; pin the destination down so
        // it doesn't count as a new "To" and trigger a re-route afterwards.
        if routeEnd == nil, let pin = session.pin, !customRoute {
            routeEnd = pin
            routeEndName = pinPlaceName
        }
        let option = customRoute ? nil : routeOptions.first(where: { $0.id == selectedRouteID })
        let stops = zip(option?.stopDistances ?? [], routeStops).map { distance, stop in
            RouteHalt(distance: distance, kind: .waypoint(wait: stop.wait))
        }
        session.followRoute(
            path,
            speed: followSpeed,
            zones: option?.speedZones ?? [],
            stops: stops,
            title: toTitle,
            pairing: pairing
        )
        if session.isFollowingRoute {
            showRouteSheet = false
        } else if let error = session.lastError {
            // Show it here; the root alert can't appear over this sheet.
            routeMessage = error
            session.lastError = nil
        }
    }

    private func saveCurrentRoute(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        func place(_ c: CLLocationCoordinate2D?, _ title: String?) -> SavedPlace? {
            c.map { SavedPlace(name: title ?? coordText($0), latitude: $0.latitude, longitude: $0.longitude) }
        }
        let route = SavedRoute(
            name: trimmed,
            mode: session.travelMode.rawValue,
            start: place(routeStart, routeStartName),
            end: customRoute ? nil : place(routeDestination, toTitle),
            stops: customRoute ? [] : routeStops,
            path: customRoute ? routeCoords.map { [$0.latitude, $0.longitude] } : nil
        )
        session.saveRoute(route)
    }

    private func loadSavedRoute(_ route: SavedRoute) {
        routeBuildTask?.cancel()
        session.travelMode = route.travelMode
        departAt = nil
        if let path = route.pathCoordinates, path.count >= 2 {
            routeStart = nil
            routeEnd = nil
            routeStartName = nil
            routeEndName = nil
            routeStops = []
            customRoute = true
            setRoute(path)
            isRouting = false
            routeMessage = nil
            return
        }
        // Road route: set the points; the sheet re-routes with fresh traffic.
        customRoute = false
        routeStart = route.start?.coordinate
        routeStartName = route.start?.name
        routeEnd = route.end?.coordinate
        routeEndName = route.end?.name
        routeStops = route.stops.map { RouteStop(name: $0.name, coordinate: $0.coordinate, wait: $0.wait) }
        routeMessage = nil
    }

    private func importGPX(_ url: URL) {
        do {
            let coords = try GPXCodec.parse(url)
            drawnPath.removeAll()
            drawMode = false
            routeStart = nil
            routeEnd = nil
            routeStartName = nil
            routeEndName = nil
            routeStops = []
            customRoute = true
            setRoute(coords)
            if let first = coords.first {
                session.pin = first
            }
            routeMessage = nil
            showRouteSheet = true
        } catch {
            routeMessage = error.localizedDescription
            showRouteSheet = true
        }
    }

    private func exportGPX() {
        let path = routeCoords.isEmpty ? drawnPath : routeCoords
        guard path.count >= 2 else {
            routeMessage = "Nothing to export."
            return
        }
        let gpx = GPXCodec.export(path)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LocusPlus-Route.gpx")
        do {
            try gpx.data(using: .utf8)?.write(to: url)
            let av = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            // Present from the top-most controller: the root is already showing
            // the Routes sheet, so presenting from it silently failed.
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               var top = scene.keyWindow?.rootViewController {
                while let presented = top.presentedViewController { top = presented }
                av.popoverPresentationController?.sourceView = top.view
                top.present(av, animated: true)
            }
        } catch {
            routeMessage = error.localizedDescription
        }
    }
}

private extension UIWindowScene {
    var keyWindow: UIWindow? { windows.first { $0.isKeyWindow } }
}

@MainActor
final class PlaceSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    var query: String = "" {
        didSet {
            completer.queryFragment = query
        }
    }

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let items = completer.results
        Task { @MainActor in self.results = items }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in self.results = [] }
    }
}
