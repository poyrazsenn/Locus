import CoreLocation
import SwiftUI

struct RoutePlannerSheet: View {
    @Binding var start: CLLocationCoordinate2D?
    @Binding var end: CLLocationCoordinate2D?
    @Binding var isRouting: Bool
    /// Shown inside the sheet. The app-wide alert lives on RootView and can't
    /// appear while this sheet is up, so route errors used to vanish.
    @Binding var message: String?
    var routeLength: CLLocationDistance
    /// Overrides the mode's base speed for the ETA (driving uses Apple's estimate).
    var followSpeed: CLLocationSpeed?
    var routeOptions: [RouteBuilder.RouteOption]
    var selectedRouteID: UUID?
    var onSelectRoute: (UUID) -> Void
    var drawnPointCount: Int
    var onPickStart: () -> Void
    var onPickEnd: () -> Void
    var onBuild: () -> Void
    var onPlay: () -> Void
    var onClear: () -> Void
    var onImportGPX: () -> Void
    var onExportGPX: () -> Void
    var onUseDrawn: (_ snapToRoads: Bool) -> Void

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(LocusTheme.statusWarn)
                            .font(.subheadline)
                    }
                }

                if session.isFollowingRoute {
                    Section("Following route") {
                        ProgressView(value: session.routeProgress)
                        Button(role: .destructive) {
                            session.stopRoute()
                        } label: {
                            Label("Stop route (stay here)", systemImage: "stop.fill")
                        }
                    }
                }

                Section("Travel mode") {
                    Picker("Mode", selection: $session.travelMode) {
                        ForEach(TravelMode.allCases) { mode in
                            Image(systemName: mode.icon).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(session.isFollowingRoute)
                }

                Section {
                    pointRow(
                        title: "Start",
                        value: start,
                        placeholder: session.simulated != nil ? "Current spoof location" : "Your real location",
                        tint: .green,
                        onPick: onPickStart,
                        onReset: start == nil ? nil : { start = nil }
                    )
                    pointRow(
                        title: "End",
                        value: end,
                        placeholder: session.pin != nil ? "Dropped pin" : "Not set",
                        tint: .red,
                        onPick: onPickEnd,
                        onReset: end == nil ? nil : { end = nil }
                    )
                    Button {
                        message = nil
                        onBuild()
                    } label: {
                        HStack {
                            Label("Build \(session.travelMode == .drive ? "driving" : "walking") route", systemImage: "road.lanes")
                            Spacer()
                            if isRouting { ProgressView() }
                        }
                    }
                    .disabled(isRouting)
                } header: {
                    Text("Road route")
                } footer: {
                    Text("Tap a row's map button, then tap the map to place that point.")
                }

                if routeOptions.count > 1 {
                    Section {
                        ForEach(routeOptions) { option in
                            Button {
                                onSelectRoute(option.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.name.isEmpty ? "Route" : "via \(option.name)")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text("\(formatDistance(option.distance)) · \(formatDuration(option.expectedTravelTime))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if option.id == selectedRouteID {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(LocusTheme.accent)
                                    }
                                }
                            }
                            .disabled(session.isFollowingRoute)
                        }
                    } header: {
                        Text("Apple Maps alternatives")
                    } footer: {
                        Text("Gray lines on the map are the other options. Pick the one that stays on main roads.")
                    }
                }

                if routeLength > 0 {
                    Section("Route") {
                        LabeledContent("Distance", value: formatDistance(routeLength))
                        LabeledContent("Follow time",
                                       value: formatDuration(routeLength / (followSpeed ?? session.travelMode.baseSpeed)))
                        Button {
                            message = nil
                            onPlay()
                        } label: {
                            Label(session.isFollowingRoute ? "Restart route" : "Follow route", systemImage: "play.fill")
                        }
                        .disabled(!pairing.hasPairingFile)
                        Button(role: .destructive, action: onClear) {
                            Label("Clear route", systemImage: "trash")
                        }
                    }
                }

                Section {
                    if drawnPointCount >= 2 {
                        Button {
                            message = nil
                            onUseDrawn(true)
                        } label: {
                            Label("Snap drawn path to roads", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        }
                        .disabled(isRouting)
                        Button {
                            message = nil
                            onUseDrawn(false)
                        } label: {
                            Label("Use drawn path as straight lines", systemImage: "pencil.tip")
                        }
                    } else {
                        Text("Tap the pencil on the map, then tap points to draw a path (\(drawnPointCount) so far).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Drawn path")
                }

                Section("GPX") {
                    Button(action: onImportGPX) {
                        Label("Import GPX", systemImage: "square.and.arrow.down")
                    }
                    Button(action: onExportGPX) {
                        Label("Export GPX", systemImage: "square.and.arrow.up")
                    }
                    .disabled(routeLength <= 0)
                }
            }
            .navigationTitle("Routes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func pointRow(
        title: String,
        value: CLLocationCoordinate2D?,
        placeholder: String,
        tint: Color,
        onPick: @escaping () -> Void,
        onReset: (() -> Void)?
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "flag.fill").foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(value.map(coordText) ?? placeholder)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let onReset {
                Button(action: onReset) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Reset \(title.lowercased())")
            }
            Button(action: onPick) {
                Image(systemName: "mappin.and.ellipse")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Pick \(title.lowercased()) on map")
        }
    }

    private func coordText(_ c: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", c.latitude, c.longitude)
    }

    private func formatDistance(_ meters: CLLocationDistance) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, fractionalPart: .hide))
    }
}
