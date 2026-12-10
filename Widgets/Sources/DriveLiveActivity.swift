import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen, Dynamic Island, and (iOS 26+) CarPlay / Apple Watch Smart Stack.
/// CarPlay shows Live Activities without any CarPlay entitlement: by default it uses the
/// compact leading/trailing views; opting into `.small` gives it the purpose-built layout below.
struct DriveLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DriveActivityAttributes.self) { context in
            DriveActivityView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(ActivityPalette.bg)
                .activitySystemActionForegroundColor(ActivityPalette.text)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StatBlock(title: "Battery", value: ActivityFmt.pct(s.socPercent),
                              color: ActivityPalette.socColor(s.socPercent))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StatBlock(title: "Wh/mi", value: ActivityFmt.whmi(s.whPerMi),
                              color: ActivityPalette.drive, alignment: .trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    SecondaryLine(state: s, isStale: context.isStale)
                }
            } compactLeading: {
                Label(ActivityFmt.pct(s.socPercent), systemImage: "bolt.car")
                    .foregroundStyle(ActivityPalette.socColor(s.socPercent))
                    .monospacedDigit()
            } compactTrailing: {
                // Arrival SoC is the number you actually care about mid-trip; otherwise efficiency.
                Text(s.hasTrip ? "→" + ActivityFmt.pct(s.arrivalSoCPercent) : ActivityFmt.whmi(s.whPerMi))
                    .foregroundStyle(s.hasTrip ? ActivityPalette.socColor(s.arrivalSoCPercent) : ActivityPalette.drive)
                    .monospacedDigit()
            } minimal: {
                Text(ActivityFmt.int(s.socPercent))
                    .foregroundStyle(ActivityPalette.socColor(s.socPercent))
                    .monospacedDigit()
            }
            .keylineTint(ActivityPalette.accent)
        }
        .supplementalActivityFamilies([.small])
    }
}

/// Picks the layout by family: `.small` = CarPlay / Watch, `.medium` = Lock Screen.
struct DriveActivityView: View {
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool
    @Environment(\.activityFamily) private var family

    var body: some View {
        switch family {
        case .small: SmallLayout(state: state, isStale: isStale)
        case .medium: LockScreenLayout(state: state, isStale: isStale)
        @unknown default: LockScreenLayout(state: state, isStale: isStale)
        }
    }
}

/// CarPlay tile / Watch Smart Stack. Glanceable: three numbers, big type, no chrome.
struct SmallLayout: View {
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            StatBlock(title: "Battery", value: ActivityFmt.pct(state.socPercent),
                      color: ActivityPalette.socColor(state.socPercent))
            StatBlock(title: "Wh/mi", value: ActivityFmt.whmi(state.whPerMi), color: ActivityPalette.drive)
            if state.hasTrip {
                StatBlock(title: "Arrive", value: ActivityFmt.pct(state.arrivalSoCPercent),
                          color: ActivityPalette.socColor(state.arrivalSoCPercent))
            } else {
                StatBlock(title: "Range", value: ActivityFmt.int(state.rangeMi), color: ActivityPalette.accent)
            }
        }
        .opacity(isStale || !state.connected ? 0.5 : 1)
        .padding(8)
    }
}

struct LockScreenLayout: View {
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                StatBlock(title: "Battery", value: ActivityFmt.pct(state.socPercent),
                          color: ActivityPalette.socColor(state.socPercent), size: 34)
                Spacer()
                StatBlock(title: "Wh/mi · 30 mi", value: ActivityFmt.whmi(state.whPerMi),
                          color: ActivityPalette.drive, size: 34, alignment: .center)
                Spacer()
                if state.hasTrip {
                    StatBlock(title: "Arrive with", value: ActivityFmt.pct(state.arrivalSoCPercent),
                              color: ActivityPalette.socColor(state.arrivalSoCPercent), size: 34, alignment: .trailing)
                } else {
                    StatBlock(title: "Est. range", value: ActivityFmt.miles(state.rangeMi),
                              color: ActivityPalette.accent, size: 34, alignment: .trailing)
                }
            }
            if let soc = state.socPercent {
                ProgressView(value: min(max(soc, 0), 100), total: 100)
                    .tint(ActivityPalette.socColor(soc))
            }
            SecondaryLine(state: state, isStale: isStale)
        }
        .padding(14)
    }
}

struct SecondaryLine: View {
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack(spacing: 6) {
            if state.hasTrip {
                Text("\(ActivityFmt.miles(state.tripRemainingMi)) to go · range \(ActivityFmt.miles(state.rangeMi))")
            } else {
                Text("Range \(ActivityFmt.miles(state.rangeMi))")
            }
            Spacer(minLength: 4)
            if !state.connected || isStale {
                Text(state.connected ? "STALE" : "NO LINK").bold().foregroundStyle(ActivityPalette.warn)
            } else if state.isMock {
                Text("MOCK").bold().foregroundStyle(ActivityPalette.warn)
            } else if state.hasTrip && state.placeholderModel {
                Text("EST.").bold().foregroundStyle(ActivityPalette.muted)
            }
        }
        .font(.caption)
        .foregroundStyle(ActivityPalette.muted)
        .monospacedDigit()
    }
}

struct StatBlock: View {
    let title: String
    let value: String
    var color: Color = ActivityPalette.text
    var size: CGFloat = 26
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(title)
                .font(DS.Typo.label).tracking(DS.Typo.labelTracking).textCase(.uppercase)
                .foregroundStyle(ActivityPalette.muted)
            Text(value)
                // Thin numerals like the app, one step heavier on small tiles (CarPlay / Watch) for legibility.
                .font(.system(size: size, weight: size >= 30 ? .light : .regular))
                .foregroundStyle(color)
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
    }
}

#Preview("Lock Screen", as: .content, using: DriveActivityAttributes(vehicleName: "ID.4")) {
    DriveLiveActivity()
} contentStates: {
    DriveActivityAttributes.ContentState(socPercent: 72, whPerMi: 286, rangeMi: 194, arrivalSoCPercent: nil,
                                         tripRemainingMi: nil, connected: true, isMock: false, placeholderModel: true)
    DriveActivityAttributes.ContentState(socPercent: 64, whPerMi: 312, rangeMi: 158, arrivalSoCPercent: 31,
                                         tripRemainingMi: 82, connected: true, isMock: false, placeholderModel: true)
}
