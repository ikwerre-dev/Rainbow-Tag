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
/// nearest friends, or the one you're finding.
struct TagLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TagActivityAttributes.self) { context in
            Group {
                if let finding = context.state.finding {
                    FindingCard(finding: finding, isStale: context.isStale)
                        .widgetURL(finding.friend.url)
                } else {
                    NearestCard(state: context.state, code: context.attributes.groupCode, isStale: context.isStale)
                }
            }
            .activityBackgroundTint(Color.black.opacity(0.82))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let lead = state.finding?.friend ?? state.nearest.first
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if let finding = state.finding {
                        AvatarRing(emoji: finding.friend.emoji, size: 46, glowing: finding.friend.isHere)
                            .padding(.leading, 4)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let finding = state.finding {
                        DirectionDial(finding: finding, size: 46).padding(.trailing, 4)
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    if let finding = state.finding {
                        VStack(spacing: 2) {
                            Text(finding.friend.name).font(.headline).lineLimit(1)
                            StatusLine(finding: finding, isStale: context.isStale)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let finding = state.finding {
                        VStack(spacing: 10) {
                            HStack(alignment: .lastTextBaseline) {
                                DistanceText(friend: finding.friend, size: 34)
                                if let vertical = finding.friend.vertical {
                                    Text(vertical)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                                Spacer()
                                StopButton()
                            }
                            ClosenessBar(closeness: finding.friend.closeness)
                        }
                        .padding(.horizontal, 6)
                        .padding(.top, 4)
                    } else {
                        NearestList(friends: state.nearest, rowHeight: 34)
                            .padding(.horizontal, 6)
                    }
                }
            } compactLeading: {
                if let lead {
                    Text(lead.emoji)
                        .font(.system(size: 16))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Rainbow.angular, lineWidth: 1.5))
                } else {
                    Circle().stroke(Rainbow.angular, lineWidth: 2).frame(width: 18, height: 18)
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
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Rainbow.angular, lineWidth: 1.5))
            }
            .widgetURL(state.finding?.friend.url ?? lead?.url)
            .keylineTint(Rainbow.colors[4])
        }
    }
}

// MARK: Nearest friends

private struct NearestCard: View {
    let state: TagActivityAttributes.ContentState
    let code: String
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(Rainbow.angular).frame(width: 10, height: 10)
                Text(state.total == 0 ? "Waiting for friends" : "Nearest of \(state.total)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(code)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.5))
                StopButton()
            }
            if state.nearest.isEmpty {
                Text("They'll appear here when they join.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
            } else {
                NearestList(friends: state.nearest, rowHeight: 38)
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .opacity(isStale ? 0.6 : 1)
    }
}

/// Rows of avatar, name, distance and a small closeness bar. Each row
/// opens that friend's finder.
private struct NearestList: View {
    let friends: [Friend]
    let rowHeight: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ForEach(friends) { friend in
                Link(destination: friend.url) {
                    HStack(spacing: 10) {
                        AvatarRing(emoji: friend.emoji, size: rowHeight, glowing: friend.isHere)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(friend.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if let vertical = friend.vertical {
                                    Text(vertical)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.6))
                                }
                            }
                            ClosenessBar(closeness: friend.closeness, height: 4)
                        }
                        Text(friend.shortDistance)
                            .font(.system(.headline, design: .rounded).weight(.bold).monospacedDigit())
                            .contentTransition(.numericText())
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                }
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
            HStack(spacing: 12) {
                AvatarRing(emoji: finding.friend.emoji, size: 48, glowing: finding.friend.isHere)
                VStack(alignment: .leading, spacing: 3) {
                    Text(finding.friend.isHere ? "You found \(finding.friend.name)" : "Finding \(finding.friend.name)")
                        .font(.headline)
                        .lineLimit(1)
                    StatusLine(finding: finding, isStale: isStale)
                }
                Spacer(minLength: 8)
                DirectionDial(finding: finding, size: 48)
            }

            HStack(alignment: .lastTextBaseline) {
                DistanceText(friend: finding.friend, size: 40)
                Spacer()
                Text([finding.directionText, finding.friend.vertical].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                ClosenessBar(closeness: finding.friend.closeness)
                StopButton()
            }
        }
        .padding(16)
        .foregroundStyle(.white)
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
            .background(Circle().fill(.white.opacity(0.1)))
            .overlay(Circle().stroke(Rainbow.angular, lineWidth: max(1.5, size * 0.06)))
            .shadow(color: glowing ? Rainbow.colors[3].opacity(0.8) : .clear, radius: 8)
    }
}

/// An arrow that points at them, or a pulse while there's no direction.
private struct DirectionDial: View {
    let finding: Finding
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.1))
            Circle().stroke(.white.opacity(0.18), lineWidth: 1)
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
                    .foregroundStyle(.white.opacity(0.75))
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
                    .foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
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
        .font(.caption.weight(.medium))
        .foregroundStyle(.white.opacity(0.65))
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
                Capsule().fill(.white.opacity(0.14))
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
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 28, height: 28)
                .background(Circle().fill(.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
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
