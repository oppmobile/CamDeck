import CamDeckKit
import SwiftUI

/// A labelled slider with value readout and a reset-to-default button.
struct SliderRow: View {
    let title: String
    var symbol: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var logarithmic = false
    var defaultValue: Double?
    var format: (Double) -> String = { String(format: "%.2f", $0) }
    var isEnabled = true
    var help: String?
    var trailing: AnyView?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
                }
                Text(title).lineLimit(1)
                Spacer(minLength: 6)
                if let trailing { trailing }
                Text(format(value)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                if let defaultValue, isEnabled, !isNear(defaultValue) {
                    Button { value = defaultValue } label: {
                        Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Reset to \(format(defaultValue))")
                }
            }
            if range.upperBound > range.lowerBound {
                slider
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .disabled(!isEnabled)
                    .controlSize(.small)
            }
        }
        .help(help ?? "")
    }

    private func isNear(_ target: Double) -> Bool {
        let tolerance = max(step ?? 0, (range.upperBound - range.lowerBound) * 0.002) / 2
        return abs(value - target) <= tolerance
    }

    /// Snaps to `step` without handing it to Slider, which would draw a tick mark per step.
    private func snapped(_ raw: Double) -> Double {
        guard let step, step > 0 else { return raw }
        let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    @ViewBuilder private var slider: some View {
        if logarithmic, range.lowerBound > 0 {
            Slider(value: Binding(
                get: { log(min(max(value, range.lowerBound), range.upperBound)) },
                set: { value = snapped(exp($0)) }
            ), in: log(range.lowerBound)...log(range.upperBound)) { Text(title) }
        } else {
            Slider(value: Binding(get: { value }, set: { value = snapped($0) }), in: range) { Text(title) }
        }
    }
}

/// Section footer text, kept leading-aligned (grouped forms otherwise align it to the trailing edge).
struct FormFooter: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Up/down/left/right buttons that repeat while held.
struct DirectionPad: View {
    let move: (Int, Int) -> Void
    let center: () -> Void

    var body: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            GridRow {
                Color.clear.frame(width: 32, height: 32)
                arrow("chevron.up", 0, 1)
                Color.clear.frame(width: 32, height: 32)
            }
            GridRow {
                arrow("chevron.left", -1, 0)
                Button(action: center) { Image(systemName: "scope").frame(width: 32, height: 32) }
                    .help("Center")
                arrow("chevron.right", 1, 0)
            }
            GridRow {
                Color.clear.frame(width: 32, height: 32)
                arrow("chevron.down", 0, -1)
                Color.clear.frame(width: 32, height: 32)
            }
        }
        .buttonStyle(.bordered)
    }

    private func arrow(_ symbol: String, _ dx: Int, _ dy: Int) -> some View {
        Button { move(dx, dy) } label: { Image(systemName: symbol).frame(width: 32, height: 32) }
            .buttonRepeatBehavior(.enabled)
    }
}

/// Small RGB + luminance histogram.
struct HistogramView: View {
    let histogram: Histogram

    var body: some View {
        Canvas { context, size in
            let channels: [([Float], Color)] = [(histogram.red, .red), (histogram.green, .green), (histogram.blue, .blue)]
            let interior = (channels.map(\.0) + [histogram.luma]).flatMap { $0.dropFirst().dropLast() }
            let peak = max(interior.max() ?? 0, 1e-6)

            func path(_ bins: [Float], closed: Bool) -> Path {
                var path = Path()
                guard bins.count > 1 else { return path }
                let step = size.width / CGFloat(bins.count - 1)
                if closed { path.move(to: CGPoint(x: 0, y: size.height)) }
                for (index, value) in bins.enumerated() {
                    let point = CGPoint(x: CGFloat(index) * step, y: size.height * (1 - CGFloat(min(value / peak, 1))))
                    if index == 0, !closed { path.move(to: point) } else { path.addLine(to: point) }
                }
                if closed {
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                }
                return path
            }

            context.blendMode = .plusLighter
            for (bins, color) in channels {
                context.fill(path(bins, closed: true), with: .color(color.opacity(0.45)))
            }
            context.blendMode = .normal
            context.stroke(path(histogram.luma, closed: false), with: .color(.white.opacity(0.85)), lineWidth: 1)
        }
        .frame(width: 190, height: 72)
        .padding(6)
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if histogram.highlightClipping > 0.01 {
                Text(String(format: "%.0f%% clipped", histogram.highlightClipping * 100))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.red.opacity(0.8), in: Capsule())
                    .padding(8)
            }
        }
        .accessibilityLabel("Histogram")
    }
}

/// Grey explanatory text used under sections.
struct Note: View {
    let text: String
    var symbol = "info.circle"

    init(_ text: String, symbol: String = "info.circle") {
        self.text = text
        self.symbol = symbol
    }

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// A rounded status pill.
struct StatusPill: View {
    let text: String
    var symbol: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(.white)
        .background(tint.opacity(0.85), in: Capsule())
    }
}

extension Double {
    func clamped(_ range: ClosedRange<Double>) -> Double { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}
