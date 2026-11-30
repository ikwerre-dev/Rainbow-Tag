import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RainbowTagWidgets: WidgetBundle {
    var body: some Widget {
        FinderLiveActivity()
    }
}

/// Lock screen card and Dynamic Island while you're finding a friend.
struct FinderLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FinderActivityAttributes.self) { context in
            LockScreenCard(attributes: context.attributes, state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.82))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.attributes.url)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    AvatarRing(emoji: context.attributes.emoji, size: 46, glowing: state.isHere)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    DirectionDial(state: state, size: 46)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.attributes.name)
                            .font(.headline)
                            .lineLimit(1)
                        StatusLine(state: state, isStale: context.isStale)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        HStack(alignment: .lastTextBaseline) {
                            DistanceText(state: state, size: 34)
                            Spacer()
                            StopButton()
                        }
                        ClosenessBar(closeness: state.closeness)
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                }
            } compactLeading: {
                Text(context.attributes.emoji)
                    .font(.system(size: 16))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Rainbow.angular, lineWidth: 1.5))
            } compactTrailing: {
                Text(state.shortDistance)
                    .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
                    .foregroundStyle(Rainbow.linear)
                    .contentTransition(.numericText())
                    .frame(maxWidth: 64)
            } minimal: {
                Text(context.attributes.emoji)
                    .font(.system(size: 14))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Rainbow.angular, lineWidth: 1.5))
            }
            .widgetURL(context.attributes.url)
            .keylineTint(Rainbow.colors[4])
        }
    }
}

// MARK: Lock screen

private struct LockScreenCard: View {
    let attributes: FinderActivityAttributes
    let state: FinderActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                AvatarRing(emoji: attributes.emoji, size: 48, glowing: state.isHere)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.isHere ? "You found \(attributes.name)" : "Finding \(attributes.name)")
                        .font(.headline)
                        .lineLimit(1)
                    StatusLine(state: state, isStale: isStale)
                }
                Spacer(minLength: 8)
                DirectionDial(state: state, size: 48)
            }

            HStack(alignment: .lastTextBaseline) {
                DistanceText(state: state, size: 40)
                Spacer()
                Text(state.directionText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                ClosenessBar(closeness: state.closeness)
                StopButton()
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .opacity(isStale ? 0.6 : 1)
    }
}

// MARK: Pieces

enum Rainbow {
    static let colors: [Color] = [
        Color(red: 1.00, green: 0.33, blue: 0.40),
        Color(red: 1.00, green: 0.62, blue: 0.25),
        Color(red: 1.00, green: 0.86, blue: 0.30),
        Color(red: 0.36, green: 0.86, blue: 0.52),
        Color(red: 0.30, green: 0.66, blue: 1.00),
        Color(red: 0.66, green: 0.45, blue: 1.00),
    ]

    static var linear: LinearGradient {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }

    static var angular: AngularGradient {
        AngularGradient(colors: colors + [colors[0]], center: .center)
    }
}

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
            .overlay(Circle().stroke(Rainbow.angular, lineWidth: size * 0.06))
            .shadow(color: glowing ? Rainbow.colors[3].opacity(0.8) : .clear, radius: 8)
    }
}

/// An arrow that points at them, or a pulse while there's no direction.
private struct DirectionDial: View {
    let state: FinderActivityAttributes.ContentState
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.1))
            Circle().stroke(.white.opacity(0.18), lineWidth: 1)
            if state.isHere {
                Image(systemName: "sparkles")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(Rainbow.linear)
            } else if let arrow = state.arrow {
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
        .accessibilityLabel(state.arrow.map { "Arrow pointing \(Int($0)) degrees" } ?? "No direction yet")
    }
}

/// "42 m", with the unit smaller.
private struct DistanceText: View {
    let state: FinderActivityAttributes.ContentState
    let size: CGFloat

    var body: some View {
        if state.isHere {
            Text("Right here")
                .font(.system(size: size * 0.8, weight: .bold, design: .rounded))
                .foregroundStyle(Rainbow.linear)
        } else {
            let parts = state.distanceParts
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
    let state: FinderActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isStale ? "exclamationmark.triangle.fill" : state.sourceSymbol)
            if isStale {
                Text("Signal lost · seen \(state.seenAt, style: .relative) ago")
            } else {
                Text(state.source)
                if let battery = state.battery {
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

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.height, geo.size.width * closeness)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14))
                Capsule()
                    .fill(Rainbow.linear)
                    .frame(width: width)
                    .shadow(color: Rainbow.colors[4].opacity(0.5), radius: 4)
            }
        }
        .frame(height: 8)
        .accessibilityLabel("Closeness \(Int(closeness * 100)) percent")
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopFindingIntent()) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityLabel("Stop finding")
    }
}

// MARK: Previews

extension FinderActivityAttributes {
    fileprivate static let preview = FinderActivityAttributes(memberHex: "0011223344556677", name: "Ada", emoji: "🦊")
}

extension FinderActivityAttributes.ContentState {
    fileprivate static let far = Self(meters: 240, approximate: false, arrow: 35, compass: "northeast",
                                      source: "GPS", sourceSymbol: "location", seenAt: .now, battery: 64)
    fileprivate static let near = Self(meters: 7, approximate: false, arrow: -20, compass: nil,
                                       source: "Ultra Wideband", sourceSymbol: "scope", seenAt: .now, battery: 64)
    fileprivate static let here = Self(meters: 1, approximate: false, arrow: 0, compass: nil,
                                       source: "Ultra Wideband", sourceSymbol: "scope", seenAt: .now, battery: 63)
    fileprivate static let waiting = Self(meters: nil, approximate: false, arrow: nil, compass: nil,
                                          source: "Mesh", sourceSymbol: "point.3.connected.trianglepath.dotted", seenAt: .now, battery: nil)
}

#Preview("Lock screen", as: .content, using: FinderActivityAttributes.preview) {
    FinderLiveActivity()
} contentStates: {
    FinderActivityAttributes.ContentState.waiting
    FinderActivityAttributes.ContentState.far
    FinderActivityAttributes.ContentState.near
    FinderActivityAttributes.ContentState.here
}

#Preview("Island expanded", as: .dynamicIsland(.expanded), using: FinderActivityAttributes.preview) {
    FinderLiveActivity()
} contentStates: {
    FinderActivityAttributes.ContentState.far
    FinderActivityAttributes.ContentState.here
}

#Preview("Island compact", as: .dynamicIsland(.compact), using: FinderActivityAttributes.preview) {
    FinderLiveActivity()
} contentStates: {
    FinderActivityAttributes.ContentState.far
    FinderActivityAttributes.ContentState.near
}
