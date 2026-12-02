import MapKit
import SwiftUI

private enum RoutePickTarget {
    case start, end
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
                start: $routeStart,
                end: $routeEnd,
                isRouting: $isRouting,
                message: $routeMessage,
                routeLength: RouteBuilder.length(of: routeCoords),
                followSpeed: followSpeed,
                routeOptions: routeOptions,
                selectedRouteID: selectedRouteID,
                onSelectRoute: selectRoute,
                drawnPointCount: drawnPath.count,
                onPickStart: { beginPicking(.start) },
                onPickEnd: { beginPicking(.end) },
                onBuild: buildRoadRoute,
                onPlay: playRoute,
                onClear: clearRoute,
                onImportGPX: { showGPXImporter = true },
                onExportGPX: exportGPX,
                onUseDrawn: useDrawnPath
            )
            // Lives inside the sheet: MapHomeView can't present a file picker
            // while it is already presenting this sheet, so Import did nothing.
            .fileImporter(isPresented: $showGPXImporter, allowedContentTypes: [.xml, .data], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    importGPX(url)
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func placePin(at point: CGPoint, proxy: MapProxy) {
        guard let coord = proxy.convert(point, from: .local) else { return }
        if let target = routePickTarget {
            switch target {
            case .start: routeStart = coord
            case .end: routeEnd = coord
            }
            routePickTarget = nil
            routeMessage = nil
            showRouteSheet = true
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
            Image(systemName: "flag.fill")
                .foregroundStyle(target == .start ? Color.green : Color.red)
            Text("Tap the map to set the route \(target == .start ? "start" : "end")")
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

    private var routeProgressBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: session.travelMode.icon)
            ProgressView(value: session.routeProgress)
            Text("\(Int(session.routeProgress * 100))%")
                .font(.caption.monospacedDigit())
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

    private var mapChromeButtons: some View {
        HStack(spacing: 4) {
            chromeIconButton("square.3.layers.3d") {
                session.mapStyleIndex = (session.mapStyleIndex + 1) % 3
            }
            chromeIconButton("point.topleft.down.to.point.bottomright.curvepath") {
                routePickTarget = nil
                showRouteSheet = true
            }
            chromeIconButton(drawMode ? "pencil.tip.crop.circle.badge.minus" : "pencil.tip.crop.circle") {
                drawMode.toggle()
                routePickTarget = nil
                if !drawMode { drawnPath.removeAll() }
            }
            .foregroundStyle(drawMode ? LocusTheme.accentSecondary : .primary)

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

    private func buildRoadRoute() {
        // Start: explicit point → current spoof → real GPS. Never fall back to the
        // dropped pin, which is also the default end (start == end → no route).
        guard let start = routeStart ?? session.simulated ?? session.realCoordinate else {
            routeMessage = "Pick a start point on the map (real location isn't available yet)."
            return
        }
        guard let end = routeEnd ?? session.pin else {
            routeMessage = "Pick an end point on the map or drop a pin first."
            return
        }
        let mode = session.travelMode
        routeBuildTask?.cancel()
        routeMessage = nil
        isRouting = true
        routeBuildTask = Task { @MainActor in
            do {
                let options = try await RouteBuilder.roadRoutes(from: start, to: end, mode: mode)
                guard !Task.isCancelled else { return }
                routeOptions = options
                selectRoute(options[0].id)
            } catch is CancellationError {
                // Superseded by a newer request.
            } catch {
                routeMessage = error.localizedDescription
            }
            if !Task.isCancelled { isRouting = false }
        }
    }

    private func selectRoute(_ id: UUID) {
        guard let option = routeOptions.first(where: { $0.id == id }) else { return }
        selectedRouteID = id
        routeCoords = option.coordinates
        frame(routeOptions.flatMap(\.coordinates))
    }

    /// Driving follows Apple's average speed for the chosen road (faster on main
    /// roads); other modes keep their own pace.
    private var followSpeed: CLLocationSpeed? {
        guard session.travelMode == .drive,
              let option = routeOptions.first(where: { $0.id == selectedRouteID }),
              option.averageSpeed > 0 else { return nil }
        return option.averageSpeed
    }

    private func useDrawnPath(snapToRoads: Bool) {
        let points = drawnPath
        guard points.count >= 2 else {
            routeMessage = "Draw at least two points first."
            return
        }
        if snapToRoads {
            let mode = session.travelMode
            runRouting {
                try await RouteBuilder.roadRoute(through: points, mode: mode)
            } onSuccess: {
                drawnPath.removeAll()
                drawMode = false
            }
        } else {
            setRoute(points)
            drawnPath.removeAll()
            drawMode = false
        }
    }

    private func runRouting(
        _ work: @escaping () async throws -> [CLLocationCoordinate2D],
        onSuccess: @escaping () -> Void = {}
    ) {
        routeBuildTask?.cancel()
        routeMessage = nil
        isRouting = true
        routeBuildTask = Task { @MainActor in
            do {
                let coords = try await work()
                guard !Task.isCancelled else { return }
                setRoute(coords)
                onSuccess()
            } catch is CancellationError {
                // Superseded by a newer request.
            } catch {
                routeMessage = error.localizedDescription
            }
            if !Task.isCancelled { isRouting = false }
        }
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
            routeMessage = "Build, draw or import a route first."
            return
        }
        session.followRoute(path, speed: followSpeed, pairing: pairing)
        if session.isFollowingRoute {
            showRouteSheet = false
        } else if let error = session.lastError {
            // Show it here; the root alert can't appear over this sheet.
            routeMessage = error
            session.lastError = nil
        }
    }

    private func importGPX(_ url: URL) {
        do {
            let coords = try GPXCodec.parse(url)
            drawnPath.removeAll()
            drawMode = false
            routeStart = nil
            routeEnd = nil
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Locus-Route.gpx")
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
