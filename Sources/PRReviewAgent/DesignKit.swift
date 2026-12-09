import Charts
import PRAgentCore
import SwiftUI

// The shared look of the menu and the windows: colored symbol badges, tinted pills, soft cards.

/// A white symbol on a colored gradient: a circle for PRs, a rounded square for panes and the app.
struct IconBadge: View {
    enum Shape { case circle, roundedSquare }

    let symbol: String
    let color: Color
    var size: CGFloat = 24
    var shape: Shape = .circle

    var body: some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
        switch shape {
        case .circle:
            glyph.background(color.gradient, in: Circle())
        case .roundedSquare:
            glyph.background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
        }
    }
}

/// A small all-caps label on a tinted capsule.
struct Pill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .fixedSize()
    }
}

/// A tinted one-line callout: errors, warnings, pending work.
struct Notice: View {
    let symbol: String
    let text: String
    let color: Color
    /// A button at the trailing edge: its title and what it does.
    var action: (title: String, run: () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.callout)
            if let action {
                Spacer(minLength: 4)
                Button(action.title, action: action.run).controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// An all-caps section title with an optional count, above its content. With a `collapseKey` the title folds the
/// section away, and the choice is remembered across launches under that key.
struct CardSection<Content: View>: View {
    let title: String
    var count: Int?
    var collapseKey: String?
    let content: Content
    @AppStorage private var collapsed: Bool

    init(title: String, count: Int? = nil, collapseKey: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.count = count
        self.collapseKey = collapseKey
        self.content = content()
        _collapsed = AppStorage(wrappedValue: false, "section.collapsed.\(collapseKey ?? "none")")
    }

    private var folds: Bool { collapseKey != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if folds {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { collapsed.toggle() }
                } label: {
                    header
                }
                .buttonStyle(.plain)
                .help(collapsed ? "Show \(title)" : "Hide \(title)")
            } else {
                header
            }
            if !(folds && collapsed) { content }
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            if folds {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
            }
            Text(title.uppercased())
            if let count { Text(verbatim: "\(count)").foregroundStyle(.tertiary) }
            Spacer(minLength: 0)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 2)
        .contentShape(Rectangle())
    }
}

/// A rounded, softly filled card; it brightens under the pointer when `hoverable`.
struct Card<Content: View>: View {
    var stroke: Color = .clear
    var hoverable = true
    var padding: CGFloat = 10
    @ViewBuilder let content: Content
    @State private var hovered = false

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hoverable && hovered ? HierarchicalShapeStyle.quaternary : .quinary))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(stroke, lineWidth: 1))
            .onHover { hovered = $0 }
    }
}

/// How a number moved against the previous period; `good` colors it (nil: neutral).
struct Trend: Equatable {
    var text: String
    /// nil: no change.
    var rising: Bool?
    var good: Bool?
}

/// A number with its label and badge. The label wraps to a second line rather than cutting off; a prominent tile
/// shows a bigger number, and either kind can carry a trend and a sparkline.
struct StatTile: View {
    let title: String
    let value: String
    let symbol: String
    let color: Color
    var trend: Trend?
    var spark: [Double] = []
    var prominent = false
    /// Small, for the menu.
    var compact = false

    var body: some View {
        Card(hoverable: false, padding: prominent ? 14 : compact ? 8 : 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: compact ? 7 : 10) {
                    IconBadge(symbol: symbol, color: color, size: prominent ? 32 : compact ? 20 : 28)
                    VStack(alignment: .leading, spacing: compact ? 0 : 2) {
                        Text(value)
                            .font(prominent ? .title.bold() : compact ? .headline : .title3.bold())
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        Text(title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let trend { TrendLabel(trend: trend) }
                    }
                    Spacer(minLength: 0)
                }
                if spark.count >= 3 { Sparkline(values: spark, color: color).frame(height: 26) }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

struct TrendLabel: View {
    let trend: Trend

    var body: some View {
        let color: Color = switch trend.good {
        case true?: .green
        case false?: .orange
        case nil: .secondary
        }
        Label(trend.text, systemImage: trend.rising.map { $0 ? "arrow.up.right" : "arrow.down.right" } ?? "arrow.right")
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
    }
}

/// A small trend line without axes.
struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { point in
            AreaMark(x: .value("i", point.offset), y: .value("v", point.element))
                .foregroundStyle(color.opacity(0.15).gradient)
                .interpolationMethod(.monotone)
            LineMark(x: .value("i", point.offset), y: .value("v", point.element))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .accessibilityHidden(true)
    }
}

/// Tiles in equal columns: as many as fit at `minWidth`, then balanced so no row holds a lone tile. Every tile in a
/// row takes the row's tallest height.
struct TileRow: Layout {
    var minWidth: CGFloat = 180
    var spacing: CGFloat = 10

    private func columns(_ count: Int, width: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let fit = max(1, min(count, Int((width + spacing) / (minWidth + spacing))))
        let rows = (count + fit - 1) / fit
        return (count + rows - 1) / rows
    }

    private func grid(_ subviews: Subviews, width: CGFloat) -> (columns: Int, tile: CGFloat, heights: [CGFloat]) {
        let columns = columns(subviews.count, width: width)
        let tile = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let heights = stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }.max() ?? 0
        }
        return (columns, tile, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let fallback = CGFloat(subviews.count) * (minWidth + spacing)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? fallback
        let g = grid(subviews, width: width)
        return CGSize(width: width, height: g.heights.reduce(0, +) + spacing * CGFloat(max(g.heights.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let g = grid(subviews, width: bounds.width)
        var y = bounds.minY
        for (row, height) in g.heights.enumerated() {
            for column in 0..<g.columns {
                let index = row * g.columns + column
                guard index < subviews.count else { break }
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (g.tile + spacing), y: y),
                    proposal: ProposedViewSize(width: g.tile, height: height))
            }
            y += height + spacing
        }
    }
}

/// A titled card: badge, title and note on the left, optional controls on the right, content below.
struct Panel<Trailing: View, Content: View>: View {
    let title: String
    var note: String?
    let symbol: String
    let color: Color
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: Content

    var body: some View {
        Card(hoverable: false, padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    IconBadge(symbol: symbol, color: color, size: 22, shape: .roundedSquare)
                    Text(title).font(.headline)
                    if let note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 8)
                    trailing
                }
                content
            }
        }
    }
}

extension Panel where Trailing == EmptyView {
    init(title: String, note: String? = nil, symbol: String, color: Color, @ViewBuilder content: () -> Content) {
        self.init(title: title, note: note, symbol: symbol, color: color, trailing: { EmptyView() }, content: content)
    }
}

extension PRState {
    var label: String {
        switch self {
        case .new: "New"
        case .approved: "Approved"
        case .changesRequested: "Changes requested"
        case .escalated: "Needs you"
        case .handsOff: "Hands off"
        case .closed: "Closed"
        }
    }

    var color: Color {
        switch self {
        case .new: .blue
        case .approved: .green
        case .changesRequested: .purple
        case .escalated: .red
        case .handsOff, .closed: .gray
        }
    }

    var symbol: String {
        switch self {
        case .new: "sparkles"
        case .approved: "checkmark"
        case .changesRequested: "text.bubble.fill"
        case .escalated: "exclamationmark"
        case .handsOff: "hand.raised.fill"
        case .closed: "xmark"
        }
    }
}
