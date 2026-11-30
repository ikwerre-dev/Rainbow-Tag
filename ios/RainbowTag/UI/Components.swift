import CoreImage.CIFilterBuiltins
import SwiftUI
import VisionKit

// MARK: Buttons

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 17)
            .foregroundStyle(Color(.systemBackground))
            .background(Color.primary, in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 17)
            .foregroundStyle(Color.primary)
            .background(Color.primary.opacity(0.1), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

/// A round icon button, like the haptics toggle.
struct CircleButtonStyle: ButtonStyle {
    var size: CGFloat = 56

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.semibold))
            .frame(width: size, height: size)
            .background(Color.primary.opacity(0.06), in: Circle())
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

// MARK: Avatar

struct AvatarBubble: View {
    var avatar: Int
    var size: CGFloat = 44
    /// The rainbow ring; off for the plain picker grid.
    var ring = true

    var body: some View {
        Text(Avatars.emoji(avatar))
            .font(.system(size: size * 0.52))
            .frame(width: size, height: size)
            .background(Color(.secondarySystemBackground), in: Circle())
            .overlay {
                if ring {
                    Circle()
                        .strokeBorder(Rainbow.angular, lineWidth: max(2, size * 0.055))
                }
            }
    }
}

/// The group-chat avatar.
struct EveryoneBubble: View {
    var size: CGFloat = 44

    var body: some View {
        Image(systemName: "person.3.fill")
            .font(.system(size: size * 0.34, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Rainbow.diagonal, in: Circle())
    }
}

// MARK: Bits

/// Fills with the rainbow as you get closer.
struct ClosenessBar: View {
    var meters: Double?
    var height: CGFloat = 8

    var body: some View {
        let closeness = Rainbow.closeness(meters: meters)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(Rainbow.linear)
                    .frame(width: max(height, geo.size.width * closeness))
                    .animation(.smooth(duration: 0.6), value: closeness)
            }
        }
        .frame(height: height)
        .accessibilityLabel("Closeness \(Int(closeness * 100)) percent")
    }
}

/// A small label with an icon: "6 m above you", "Walking", "64%".
struct InfoChip: View {
    var symbol: String
    var text: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: Capsule())
    }
}

/// The red count on chat buttons.
struct UnreadBadge: View {
    var count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .frame(minWidth: 18, minHeight: 18)
                .background(Color.red, in: Capsule())
        }
    }
}

extension View {
    /// A rounded card on the grouped background.
    func card(padding: CGFloat = 16) -> some View {
        self
            .padding(padding)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

// MARK: Tech chips

struct TechChips: View {
    var active: Set<Tech>
    var hops: UInt8?
    var uwbSupported: Bool

    var body: some View {
        FlowRow {
            ForEach(Tech.allCases) { tech in
                let on = active.contains(tech)
                Label(label(tech), systemImage: tech.symbol)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .foregroundStyle(on ? Color(.systemBackground) : Color.secondary)
                    .background(on ? Color.primary : Color.primary.opacity(0.05), in: Capsule())
                    .opacity(tech == .uwb && !uwbSupported ? 0.4 : 1)
            }
        }
    }

    private func label(_ tech: Tech) -> String {
        if tech == .mesh, let hops, hops > 0, active.contains(.mesh) {
            return "Mesh · \(hops) hop\(hops == 1 ? "" : "s")"
        }
        return tech.rawValue
    }
}

/// Wraps chips onto new lines.
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: Status

struct StatusDots: View {
    @EnvironmentObject var engine: MeshEngine

    var body: some View {
        HStack(spacing: 10) {
            dot("dot.radiowaves.left.and.right", engine.bluetoothOn)
            dot("globe", engine.internetOn)
            dot("location", engine.myLocation != nil)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Bluetooth \(engine.bluetoothOn ? "on" : "off"), internet \(engine.internetOn ? "connected" : "offline"), GPS \(engine.myLocation != nil ? "fixed" : "searching")"
        )
    }

    private func dot(_ symbol: String, _ on: Bool) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(on ? Color.primary : Color.secondary.opacity(0.4))
    }
}

// MARK: Formatting

enum Ago {
    static func text(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 10 { return "now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60) min ago" }
        return "\(s / 3600) h ago"
    }
}

// MARK: QR code

struct QRCodeImage: View {
    var text: String

    var body: some View {
        if let image = Self.make(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        }
    }

    static func make(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Live camera QR scanner. Falls back to a hint on devices without it.
struct QRScanner: View {
    var onScan: (String) -> Void

    var body: some View {
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            ScannerRepresentable(onScan: onScan)
        } else {
            ContentUnavailableView(
                "Scanner unavailable",
                systemImage: "qrcode.viewfinder",
                description: Text("Point your Camera app at the group's QR code instead. It opens Rainbow Tag.")
            )
        }
    }
}

private struct ScannerRepresentable: UIViewControllerRepresentable {
    var onScan: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onScan: (String) -> Void
        private var done = false

        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let value = code.payloadStringValue, !done {
                    done = true
                    scanner.stopScanning()
                    onScan(value)
                }
            }
        }
    }
}
