import AppKit
import SwiftUI

private struct CardStyle: ViewModifier {
    var padding: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quinary.opacity(0.6), in: shape)
            .overlay(shape.strokeBorder(.separator.opacity(0.8), lineWidth: 1))
    }
}

extension View {
    func card(padding: CGFloat = 20) -> some View {
        modifier(CardStyle(padding: padding))
    }
}

struct SolidButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .background(Color.primary.opacity(configuration.isPressed ? 0.7 : 0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

struct OutlineButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .font(.body.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(configuration.isPressed ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: shape)
            .overlay(shape.strokeBorder(.separator, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(shape)
    }
}

extension ButtonStyle where Self == SolidButtonStyle {
    static var solid: SolidButtonStyle { SolidButtonStyle() }
}

extension ButtonStyle where Self == OutlineButtonStyle {
    static var outline: OutlineButtonStyle { OutlineButtonStyle() }
}

struct StatusPill: View {
    var text: String
    var symbol: String?
    var tint: Color
    var busy = false

    var body: some View {
        HStack(spacing: 6) {
            if busy {
                ProgressView().controlSize(.mini)
            } else if let symbol {
                Image(systemName: symbol).imageScale(.small)
            }
            Text(text).lineLimit(1).truncationMode(.middle).monospacedDigit()
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 11)
        .padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

struct Segment: Identifiable {
    var label: String
    var bytes: Int64
    var color: Color

    var id: String { label }
}

struct Donut: View {
    var segments: [Segment]
    var total: Int64?
    var lineWidth: CGFloat = 14
    var gap: Double = 0.012

    var body: some View {
        let shown = segments.filter { $0.bytes > 0 }
        let whole = Double(max(total ?? shown.reduce(0) { $0 + $1.bytes }, 1))
        let gap = shown.count > 1 ? gap : 0
        ZStack {
            Circle().stroke(.quaternary, lineWidth: lineWidth)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, segment in
                let start = shown.prefix(index).reduce(0) { $0 + Double($1.bytes) } / whole
                let end = start + Double(segment.bytes) / whole
                Circle()
                    .trim(from: start + gap / 2, to: max(start + gap / 2, end - gap / 2))
                    .stroke(segment.color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
            }
        }
        .rotationEffect(.degrees(-90))
        .padding(lineWidth / 2)
        .accessibilityElement()
        .accessibilityLabel(segments.map { "\($0.label) \($0.bytes.formattedBytes)" }.joined(separator: ", "))
    }
}

struct SizeText: View {
    var bytes: Int64
    var size: CGFloat = 15
    var weight: Font.Weight = .semibold
    var prefix = ""

    var body: some View {
        let text = bytes.formattedBytes
        let split = text.lastIndex(of: " ")
        let number = split.map { String(text[..<$0]) } ?? text
        let unit = split.map { String(text[text.index(after: $0)...]) } ?? ""
        let lead = Text(prefix + number).font(.system(size: size, weight: weight))
        let tail = Text(unit.isEmpty ? "" : " " + unit)
            .font(.system(size: max(11, size * 0.6), weight: .medium))
            .foregroundStyle(.secondary)
        Text("\(lead)\(tail)")
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel(prefix + text)
    }
}

struct FigurePill: View {
    var label: String
    var bytes: Int64
    var color: Color

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).foregroundStyle(.secondary)
            Text(bytes > 0 ? bytes.formattedBytes : "–")
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(.quinary, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct IconTile: View {
    var symbol: String
    var color: Color
    var size: CGFloat = 32

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color.gradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct LegendLabel: View {
    var text: String
    var color: Color

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }
}

struct Hatch: View {
    var color: Color

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 5
            }
            context.stroke(path, with: .color(color), lineWidth: 1.5)
        }
    }
}
