import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RainbowTagWidgets: WidgetBundle {
    var body: some Widget {
        TagLiveActivity()
    }
}

typealias Friend = TagActivityAttributes.Friend
typealias Finding = TagActivityAttributes.Finding

/// Lock screen card and Dynamic Island for a Rainbow Tag session: your
/// nearest friends, or the one you're finding. Uses the system's own
/// background so it sits naturally on any Lock Screen.
struct TagLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TagActivityAttributes.self) { context in
            Group {
                if let finding = context.state.finding {
                    FindingCard(finding: finding, isStale: context.isStale)
                        .widgetURL(finding.friend.url)
                } else {
                    NearestCard(state: context.state, isStale: context.isStale)
                        .widgetURL(context.state.nearest.first?.url)
                }
            }
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            let state = context.state
            let lead = state.finding?.friend ?? state.nearest.first
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if let lead {
                        AvatarRing(emoji: lead.emoji, size: 52, glowing: lead.isHere)
                            .padding(.leading, 6)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let finding = state.finding {
                        DirectionDial(finding: finding, size: 52).padding(.trailing, 6)
                    } else if let lead {
                        DistanceText(friend: lead, size: 30)
                            .padding(.trailing, 8)
                            .frame(maxHeight: .infinity)
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    if let lead {
                        VStack(spacing: 2) {
                            Text(lead.name).font(.headline).lineLimit(1)
                            Text(subtitle(lead, finding: state.finding))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("Waiting for friends").font(.headline)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        if let finding = state.finding {
                            HStack(alignment: .lastTextBaseline) {
                                DistanceText(friend: finding.friend, size: 30)
                                Spacer()
                                Text(finding.directionText)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let lead { ClosenessBar(closeness: lead.closeness, height: 6) }
                        HStack(spacing: 6) {
                            if state.finding == nil {
                                OthersRow(friends: Array(state.nearest.dropFirst()), total: state.total)
                            }
                            Spacer(minLength: 0)
                            StopButton()
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                }
            } compactLeading: {
                if let lead {
                    Text(lead.emoji)
                        .font(.system(size: 15))
                        .frame(width: 24, height: 24)
                        .overlay(Circle().strokeBorder(Rainbow.angular, lineWidth: 2))
                } else {
                    Circle().strokeBorder(Rainbow.angular, lineWidth: 2.5).frame(width: 18, height: 18)
                }
            } compactTrailing: {
                Text(lead?.shortDistance ?? "\(state.total)")
                    .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
                    .foregroundStyle(Rainbow.linear)
                    .contentTransition(.numericText())
                    .frame(maxWidth: 64)
            } minimal: {
                Text(lead?.emoji ?? "🌈")
                    .font(.system(size: 14))
                    .frame(width: 24, height: 24)
                    .overlay(Circle().strokeBorder(Rainbow.angular, lineWidth: 2))
            }
            .widgetURL(lead?.url)
            .keylineTint(Rainbow.colors[4])
        }
    }

    private func subtitle(_ friend: Friend, finding: Finding?) -> String {
        if let finding { return [finding.source, friend.vertical].compactMap { $0 }.joined(separator: " · ") }
        return friend.vertical ?? "Nearest friend"
    }
}

// MARK: Nearest friends

private struct NearestCard: View {
    let state: TagActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(spacing: 14) {
            if let lead = state.nearest.first {
                HStack(spacing: 14) {
                    AvatarRing(emoji: lead.emoji, size: 52, glowing: lead.isHere)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(lead.isHere ? "\(lead.name) is right here" : lead.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(isStale ? "Signal lost" : (lead.vertical.map { "Nearest · \($0)" } ?? "Nearest friend"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    DistanceText(friend: lead, size: 38)
                }
                ClosenessBar(closeness: lead.closeness, height: 6)
                if state.nearest.count > 1 || state.total > state.nearest.count {
                    HStack {
                        OthersRow(friends: Array(state.nearest.dropFirst()), total: state.total)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    Circle().strokeBorder(Rainbow.angular, lineWidth: 4).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Rainbow Tag is live").font(.headline)
                        Text("Your friends appear here when they join.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .padding(18)
        .opacity(isStale ? 0.6 : 1)
    }
}

/// "🐼 Bo 180 m  🦁 Cy 1.3 km  +2": everyone after the nearest, as capsules.
private struct OthersRow: View {
    let friends: [Friend]
    let total: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(friends) { friend in
                Link(destination: friend.url) {
                    HStack(spacing: 5) {
                        Text(friend.emoji).font(.system(size: 13))
                        Text(friend.name).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(friend.shortDistance)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.primary.opacity(0.08), in: Capsule())
                }
            }
            let rest = total - friends.count - 1
            if rest > 0 {
                Text("+\(rest)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(.primary.opacity(0.08), in: Capsule())
            }
        }
    }
}

// MARK: Finding one friend

private struct FindingCard: View {
    let finding: Finding
    let isStale: Bool

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                DirectionDial(finding: finding, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(finding.friend.emoji)
                        Text(finding.friend.isHere ? "You found \(finding.friend.name)" : finding.friend.name)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    StatusLine(finding: finding, isStale: isStale)
                }
                Spacer(minLength: 8)
                DistanceText(friend: finding.friend, size: 38)
            }
            ClosenessBar(closeness: finding.friend.closeness, height: 6)
        }
        .padding(18)
        .opacity(isStale ? 0.6 : 1)
    }
}

// MARK: Pieces

/// The friend's emoji inside a rainbow ring.
private struct AvatarRing: View {
    let emoji: String
    let size: CGFloat
    var glowing = false

    var body: some View {
        Text(emoji)
            .font(.system(size: size * 0.5))
            .frame(width: size, height: size)
            .background(Circle().fill(.primary.opacity(0.08)))
            .overlay(Circle().strokeBorder(Rainbow.angular, lineWidth: max(2, size * 0.06)))
            .shadow(color: glowing ? Rainbow.colors[3].opacity(0.8) : .clear, radius: 8)
    }
}

/// An arrow that points at them, or a pulse while there's no direction.
private struct DirectionDial: View {
    let finding: Finding
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(.primary.opacity(0.08))
            Circle().strokeBorder(Rainbow.angular, lineWidth: 2).opacity(0.5)
            if finding.friend.isHere {
                Image(systemName: "sparkles")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(Rainbow.linear)
            } else if let arrow = finding.arrow {
                Image(systemName: "location.north.fill")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(Rainbow.linear)
                    .rotationEffect(.degrees(arrow))
            } else {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(finding.arrow.map { "Arrow pointing \(Int($0)) degrees" } ?? "No direction yet")
    }
}

/// "42 m", with the unit smaller.
private struct DistanceText: View {
    let friend: Friend
    let size: CGFloat

    var body: some View {
        if friend.isHere {
            Text("Right here")
                .font(.system(size: size * 0.8, weight: .bold, design: .rounded))
                .foregroundStyle(Rainbow.linear)
        } else {
            let parts = friend.distanceParts
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(parts.value)
                    .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                Text(parts.unit)
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// How the distance is measured and when they were last seen.
private struct StatusLine: View {
    let finding: Finding
    let isStale: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isStale ? "exclamationmark.triangle.fill" : finding.sourceSymbol)
            if isStale {
                Text("Signal lost · seen \(finding.friend.seenAt, style: .relative) ago")
            } else {
                Text(finding.source)
                if let battery = finding.battery {
                    Text("· \(battery)%")
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// Fills with the rainbow as you get closer.
private struct ClosenessBar: View {
    let closeness: Double
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.1))
                Capsule()
                    .fill(Rainbow.linear)
                    .frame(width: max(height, geo.size.width * closeness))
            }
        }
        .frame(height: height)
        .accessibilityLabel("Closeness \(Int(closeness * 100)) percent")
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopSessionIntent()) {
            Label("End", systemImage: "xmark")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.primary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("End live session")
    }
}

// MARK: Previews

extension TagActivityAttributes {
    fileprivate static let preview = TagActivityAttributes(groupCode: "04821")
}

extension TagActivityAttributes.ContentState {
    fileprivate static let ada = Friend(memberHex: "01", name: "Ada", emoji: "🦊", meters: 42, approximate: false,
                                        vertical: "↑ 6 m", seenAt: .now)
    fileprivate static let bo = Friend(memberHex: "02", name: "Bo", emoji: "🐼", meters: 180, approximate: false,
                                       vertical: nil, seenAt: .now)
    fileprivate static let cy = Friend(memberHex: "03", name: "Cy", emoji: "🦁", meters: 1300, approximate: false,
                                       vertical: nil, seenAt: .now)

    fileprivate static let nearest = Self(nearest: [ada, bo, cy], total: 5, finding: nil)
    fileprivate static let empty = Self(nearest: [], total: 0, finding: nil)
    fileprivate static let finding = Self(nearest: [ada, bo, cy], total: 5, finding: Finding(
        friend: ada, arrow: 35, compass: "northeast", source: "GPS", sourceSymbol: "location", battery: 64))
}

#Preview("Lock screen", as: .content, using: TagActivityAttributes.preview) {
    TagLiveActivity()
} contentStates: {
    TagActivityAttributes.ContentState.nearest
    TagActivityAttributes.ContentState.finding
    TagActivityAttributes.ContentState.empty
}

#Preview("Island expanded", as: .dynamicIsland(.expanded), using: TagActivityAttributes.preview) {
    TagLiveActivity()
} contentStates: {
    TagActivityAttributes.ContentState.nearest
    TagActivityAttributes.ContentState.finding
}

#Preview("Island compact", as: .dynamicIsland(.compact), using: TagActivityAttributes.preview) {
    TagLiveActivity()
} contentStates: {
    TagActivityAttributes.ContentState.nearest
    TagActivityAttributes.ContentState.finding
}
