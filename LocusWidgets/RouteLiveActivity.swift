import ActivityKit
import SwiftUI
import WidgetKit

private let accent = Color(red: 0.35, green: 0.78, blue: 0.72)
private let warn = Color(red: 0.98, green: 0.78, blue: 0.28)
private let bad = Color(red: 0.92, green: 0.32, blue: 0.36)

/// Lock screen + Dynamic Island view of the route being followed.
struct RouteLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RouteActivityAttributes.self) { context in
            LockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.75))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(context.state.phase.title)
                    } icon: {
                        Image(systemName: context.state.phase.icon(mode: context.attributes.modeIcon))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(context.state.phase.color)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    SpeedText(kmh: context.state.speedKmh)
                        .font(.title3.weight(.bold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(context.attributes.destination)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Text(formatDistance(context.state.remainingMeters) + " left")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: context.state.progress)
                            .tint(accent)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.phase.icon(mode: context.attributes.modeIcon))
                    .foregroundStyle(context.state.phase.color)
            } compactTrailing: {
                Text("\(Int(context.state.speedKmh.rounded()))")
                    .font(.caption.weight(.semibold).monospacedDigit())
            } minimal: {
                Image(systemName: context.state.phase.icon(mode: context.attributes.modeIcon))
                    .foregroundStyle(context.state.phase.color)
            }
            .keylineTint(accent)
        }
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<RouteActivityAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: context.state.phase.icon(mode: context.attributes.modeIcon))
                    .font(.title3)
                    .foregroundStyle(context.state.phase.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(context.state.phase.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(context.state.phase.color)
                    Text(context.attributes.destination)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer()
                SpeedText(kmh: context.state.speedKmh)
                    .font(.title2.weight(.bold))
            }
            ProgressView(value: context.state.progress)
                .tint(accent)
            HStack {
                Text("Locus+")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatDistance(context.state.remainingMeters) + " left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .foregroundStyle(.white)
    }
}

private struct SpeedText: View {
    let kmh: Double

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text("\(Int(kmh.rounded()))").monospacedDigit()
            Text("km/h").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private func formatDistance(_ meters: Double) -> String {
    Measurement(value: max(0, meters), unit: UnitLength.meters)
        .formatted(.measurement(width: .abbreviated, usage: .road))
}

private extension RouteActivityAttributes.ContentState.Phase {
    var title: String {
        switch self {
        case .driving: return "On the way"
        case .traffic: return "Slow traffic"
        case .redLight: return "Red light"
        case .waiting: return "Waiting at stop"
        case .paused: return "Paused"
        }
    }

    func icon(mode: String) -> String {
        switch self {
        case .driving: return mode
        case .traffic: return "car.2.fill"
        case .redLight: return "light.beacon.max.fill"
        case .waiting: return "mappin.circle.fill"
        case .paused: return "pause.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .driving: return accent
        case .traffic, .waiting, .paused: return warn
        case .redLight: return bad
        }
    }
}
