import ActivityKit
import Foundation
import Observation

/// Owns the single drive Live Activity. Updated locally from the app (no APNs push server):
/// the bluetooth-central background mode keeps the poll loop, and therefore these updates, alive
/// while the phone is locked or CarPlay is in front.
@MainActor
@Observable
final class LiveActivityController {
    typealias State = DriveActivityAttributes.ContentState

    enum StartError: LocalizedError {
        case unsupportedOS, disabledByUser
        var errorDescription: String? {
            switch self {
            case .unsupportedOS: "Live Activities need iOS 18 or later."
            case .disabledByUser: "Live Activities are off for ID.4 Energy in Settings."
            }
        }
    }

    /// Minimum spacing between routine updates. ActivityKit throttles chatty apps; SoC and
    /// rolling Wh/mi don't move faster than this anyway.
    @ObservationIgnored var minInterval: TimeInterval = 10
    /// If updates stop (BLE dropped, app killed) the activity greys out after this.
    static let staleAfter: TimeInterval = 120

    private(set) var isActive = false
    /// Set when the user swipes the activity away; suppresses auto-start until the next drive.
    private(set) var dismissedByUser = false
    private(set) var lastError: String?

    @ObservationIgnored private var activity: Activity<DriveActivityAttributes>?
    @ObservationIgnored private var lastSent: State?
    @ObservationIgnored private var lastSentAt = Date.distantPast
    @ObservationIgnored private var watcher: Task<Void, Never>?

    init() {
        // Re-adopt an activity left over from a previous launch so we don't stack duplicates.
        if let existing = Activity<DriveActivityAttributes>.activities.first {
            adopt(existing)
        }
    }

    var systemAllowsActivities: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    /// Must be called while the app is in the foreground; ActivityKit refuses requests from the background.
    func start(vehicleName: String, state: State) throws {
        guard activity == nil else { update(state, force: true); return }
        guard #available(iOS 18, *) else { throw StartError.unsupportedOS }
        guard systemAllowsActivities else { throw StartError.disabledByUser }
        do {
            let a = try Activity.request(
                attributes: DriveActivityAttributes(vehicleName: vehicleName),
                content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleAfter)),
                pushType: nil)
            dismissedByUser = false
            lastError = nil
            lastSent = state
            lastSentAt = Date()
            adopt(a)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Cheap to call on every sample; only forwards meaningful changes, at most every `minInterval`.
    func update(_ state: State, force: Bool = false) {
        guard let activity else { return }
        let now = Date()
        if !force {
            guard state != lastSent else {
                // Nothing changed, but keep pushing the stale date out every so often while connected.
                guard state.connected, now.timeIntervalSince(lastSentAt) > Self.staleAfter / 2 else { return }
                return send(state, to: activity, at: now)
            }
            let linkChanged = state.connected != lastSent?.connected
            guard linkChanged || now.timeIntervalSince(lastSentAt) >= minInterval else { return }
        }
        send(state, to: activity, at: now)
    }

    func end() async {
        guard let activity else { return }
        let final = lastSent ?? State(connected: false, isMock: false, placeholderModel: true)
        // Leave the last numbers on the Lock Screen briefly, then let the system remove it.
        await activity.end(ActivityContent(state: final, staleDate: nil),
                           dismissalPolicy: .after(Date().addingTimeInterval(15 * 60)))
        clear()
    }

    /// Next drive (new connection) may auto-start again even if the last one was swiped away.
    func resetDismissal() { dismissedByUser = false }

    // MARK: Private

    private func send(_ state: State, to activity: Activity<DriveActivityAttributes>, at now: Date) {
        lastSent = state
        lastSentAt = now
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(Self.staleAfter))
        Task { await activity.update(content) }
    }

    private func adopt(_ a: Activity<DriveActivityAttributes>) {
        activity = a
        isActive = true
        watcher?.cancel()
        watcher = Task { [weak self] in
            for await s in a.activityStateUpdates {
                guard s == .dismissed || s == .ended else { continue }
                await MainActor.run {
                    guard let self, self.activity?.id == a.id else { return }
                    if s == .dismissed { self.dismissedByUser = true }
                    self.clear()
                }
                return
            }
        }
    }

    private func clear() {
        watcher?.cancel()
        watcher = nil
        activity = nil
        isActive = false
    }
}

extension DriveActivityAttributes.ContentState {
    init(connected: Bool, isMock: Bool, placeholderModel: Bool) {
        self.init(socPercent: nil, whPerMi: nil, rangeMi: nil, arrivalSoCPercent: nil, tripRemainingMi: nil,
                  connected: connected, isMock: isMock, placeholderModel: placeholderModel)
    }
}
