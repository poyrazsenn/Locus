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

    var onPickFrom: () -> Void
    var onResetFrom: () -> Void
    var onPickTo: () -> Void
    var onSwap: () -> Void
    var onSelectRoute: (UUID) -> Void
    var onStart: () -> Void
    var onDraw: () -> Void
    var onImportGPX: () -> Void
    var onExportGPX: () -> Void
    var onClear: () -> Void

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss
    @State private var showMore = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if session.isFollowingRoute {
                        followingCard
                    } else {
                        endpointsCard
                        modePicker
                        if session.travelMode == .drive {
                            trafficToggle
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
                Text("Traffic").font(.subheadline.weight(.semibold))
                Text(TomTomRouting.isConfigured
                     ? "Live jams and speed limits from TomTom, plus random red lights. Bends are always taken slower."
                     : "Random red lights and slow traffic. Add a TomTom key in Settings for live traffic. Bends are always taken slower.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(LocusTheme.accent)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                Text("On the way").font(.headline)
                Spacer()
                Text("\(Int(session.routeProgress * 100))%")
                    .font(.headline.monospacedDigit())
            }
            ProgressView(value: session.routeProgress)
            HStack(spacing: 6) {
                Image(systemName: "speedometer")
                Text("\(Int(session.routeSpeedKmh.rounded())) km/h")
                    .monospacedDigit()
                if session.isInTraffic {
                    Text("· Traffic")
                        .foregroundStyle(LocusTheme.statusWarn)
                }
            }
            .font(.subheadline.weight(.semibold))
            if routeLength > 0 {
                Text("\(formatDistance(routeLength * (1 - session.routeProgress))) left")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                session.stopRoute()
            } label: {
                Label("Stop here", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
