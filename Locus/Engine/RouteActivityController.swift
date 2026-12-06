import ActivityKit
import Foundation

/// Starts, updates and ends the lock-screen / Dynamic Island Live Activity for
/// the route being followed. Every call is best-effort: when Live Activities
/// are off or unsupported (e.g. inside LiveContainer) nothing happens.
@MainActor
final class RouteActivityController {
    private var activity: Activity<RouteActivityAttributes>?
    private var lastState: RouteActivityAttributes.ContentState?
    private var lastUpdate = Date.distantPast

    func start(destination: String, modeIcon: String, state: RouteActivityAttributes.ContentState) {
        end()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = RouteActivityAttributes(destination: destination, modeIcon: modeIcon)
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            lastState = state
            lastUpdate = Date()
        } catch {
            activity = nil
        }
    }

    /// Throttled: at most every 2 s, or right away when the phase changes
    /// (stopped at a light, paused, …).
    func update(_ state: RouteActivityAttributes.ContentState) {
        guard let activity else { return }
        let phaseChanged = state.phase != lastState?.phase
        guard phaseChanged || Date().timeIntervalSince(lastUpdate) >= 2 else { return }
        lastState = state
        lastUpdate = Date()
        Task {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    func end(final state: RouteActivityAttributes.ContentState? = nil) {
        guard let activity else { return }
        self.activity = nil
        lastState = nil
        let content = state.map { ActivityContent(state: $0, staleDate: nil) }
        Task {
            await activity.end(content, dismissalPolicy: state == nil ? .immediate : .after(.now + 60))
        }
    }
}
