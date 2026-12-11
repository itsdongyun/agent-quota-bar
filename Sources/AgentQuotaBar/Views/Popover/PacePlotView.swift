import AppKit
import SwiftUI

/// A marker on a pace plot. `x` is the elapsed fraction of the window, `y` the used fraction (both `0...1`).
struct PacePlotMarker: Identifiable {
    enum Style {
        /// Weekly window.
        case filled
        /// 5-hour or daily window.
        case ring
    }

    let id: String
    let x: Double
    let y: Double
    let color: Color
    let style: Style
    let label: String
    let help: String
}

/// Pace plot with a rectangular grid, a dotted even-pace diagonal, and usage markers.
struct PacePlotView: View {
    let markers: [PacePlotMarker]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let labelCenters = placeLabels(in: size)
            ZStack(alignment: .topLeading) {
                grid

                ForEach(orderedMarkers) { marker in
                    markerView(marker)
                        .position(position(of: marker, in: size))
                        .help(marker.help)
                }

                ForEach(markers) { marker in
                    if let center = labelCenters[marker.id] {
                        Text(marker.label)
                            .font(Font(DesignTokens.Typography.chartLabel))
                            // The marker's own color ties the label to it.
                            .foregroundStyle(marker.color)
                            .fixedSize()
                            .position(center)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .aspectRatio(DesignTokens.Layout.chartAspectRatio, contentMode: .fit)
        // Room for labels of markers on the top or bottom edge, which stay level with their marker.
        .padding(.vertical, DesignTokens.Layout.chartLabelHeight / 2)
    }

    /// Rings first so a weekly marker on the same spot stays on top.
    private var orderedMarkers: [PacePlotMarker] {
        markers.filter { $0.style == .ring } + markers.filter { $0.style == .filled }
    }

    private var grid: some View {
        Canvas { context, size in
            let lineInset = DesignTokens.Stroke.hairline / 2
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: lineInset, dy: lineInset)
            let divisions = DesignTokens.Layout.chartGridDivisions
            var grid = Path(rect)
            for step in 1..<divisions {
                let fraction = CGFloat(step) / CGFloat(divisions)
                let x = rect.minX + rect.width * fraction
                let y = rect.minY + rect.height * fraction
                grid.move(to: CGPoint(x: x, y: rect.minY))
                grid.addLine(to: CGPoint(x: x, y: rect.maxY))
                grid.move(to: CGPoint(x: rect.minX, y: y))
                grid.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(grid, with: .color(DesignTokens.Colors.chartGridLine), lineWidth: DesignTokens.Stroke.hairline)

            var diagonal = Path()
            diagonal.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            diagonal.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            context.stroke(
                diagonal,
                with: .color(DesignTokens.Colors.chartPaceLine),
                style: DesignTokens.Stroke.chartPaceLine
            )
        }
    }

    private func markerView(_ marker: PacePlotMarker) -> some View {
        Group {
            switch marker.style {
            case .filled:
                Circle().fill(marker.color)
            case .ring:
                Circle().strokeBorder(marker.color, lineWidth: DesignTokens.Stroke.chartRingWidth)
            }
        }
        .frame(width: DesignTokens.Layout.chartMarkerSize, height: DesignTokens.Layout.chartMarkerSize)
    }

    private func position(of marker: PacePlotMarker, in size: CGSize) -> CGPoint {
        CGPoint(
            x: CGFloat(max(0, min(1, marker.x))) * size.width,
            y: CGFloat(1 - max(0, min(1, marker.y))) * size.height
        )
    }

    /// Places each label next to its own marker: right, left, above, below, then the corners, taking the
    /// first spot that stays in the plot and clear of every marker and placed label. The most hemmed-in
    /// markers choose first. When no spot is clear, the one overlapping least is used, so a label never
    /// drifts away from its marker. Markers with the same label on nearly the same spot share one label.
    private func placeLabels(in size: CGSize) -> [String: CGPoint] {
        let labelHeight = DesignTokens.Layout.chartLabelHeight
        let markerSize = DesignTokens.Layout.chartMarkerSize
        let markerRadius = markerSize / 2
        let gap = DesignTokens.Layout.chartLabelGap
        let inset = markerRadius + gap
        // Labels may reach half a line past the top and bottom edges: the plot is padded for that.
        let bounds = CGRect(x: 0, y: -labelHeight / 2, width: size.width, height: size.height + labelHeight)

        struct Item {
            let id: String
            let label: String
            let anchor: CGPoint
            let width: CGFloat
        }

        let items = markers.map { marker in
            Item(
                id: marker.id,
                label: marker.label,
                anchor: position(of: marker, in: size),
                width: marker.label.size(withAttributes: [.font: DesignTokens.Typography.chartLabel]).width
            )
        }
        let markerRects = items.map { item in
            CGRect(x: item.anchor.x - markerRadius, y: item.anchor.y - markerRadius, width: markerSize, height: markerSize)
        }

        func candidates(for item: Item) -> [CGRect] {
            let ax = item.anchor.x
            let ay = item.anchor.y
            let w = item.width
            let aboveY = ay - inset - labelHeight
            let belowY = ay + inset
            let levelY = ay - labelHeight / 2
            let spots = [
                CGRect(x: ax + inset, y: levelY, width: w, height: labelHeight),
                CGRect(x: ax - inset - w, y: levelY, width: w, height: labelHeight),
                CGRect(x: ax - w / 2, y: aboveY, width: w, height: labelHeight),
                CGRect(x: ax - w / 2, y: belowY, width: w, height: labelHeight),
                CGRect(x: ax, y: aboveY, width: w, height: labelHeight),
                CGRect(x: ax - w, y: aboveY, width: w, height: labelHeight),
                CGRect(x: ax, y: belowY, width: w, height: labelHeight),
                CGRect(x: ax - w, y: belowY, width: w, height: labelHeight),
            ]
            // A spot above or below may slide sideways to stay in the plot; a spot beside may not, or it
            // would cover its own marker.
            return spots.enumerated().compactMap { index, rect in
                var rect = rect
                if index >= 2 {
                    rect.origin.x = min(max(rect.minX, bounds.minX), bounds.maxX - w)
                }
                return bounds.contains(rect) ? rect : nil
            }
        }

        func overlap(_ rect: CGRect, _ others: [CGRect]) -> CGFloat {
            others.reduce(0) { total, other in
                let shared = rect.insetBy(dx: 0.5, dy: 0.5).intersection(other.insetBy(dx: 0.5, dy: 0.5))
                return total + (shared.isNull ? 0 : shared.width * shared.height)
            }
        }

        // Identical labels on (nearly) the same spot would only repeat each other.
        var shown: [Int] = []
        for index in items.indices {
            let item = items[index]
            let repeats = shown.contains { other in
                items[other].label == item.label
                    && hypot(items[other].anchor.x - item.anchor.x, items[other].anchor.y - item.anchor.y) <= markerSize
            }
            if !repeats { shown.append(index) }
        }

        let freeSpotCounts = Dictionary(uniqueKeysWithValues: shown.map { index in
            (index, candidates(for: items[index]).filter { overlap($0, markerRects) == 0 }.count)
        })
        let order = shown.sorted { (freeSpotCounts[$0] ?? 0, $0) < (freeSpotCounts[$1] ?? 0, $1) }

        var placed: [CGRect] = []
        var result: [String: CGPoint] = [:]
        for index in order {
            let item = items[index]
            let spots = candidates(for: item)
            let obstacles = markerRects + placed
            let fallback = CGRect(x: item.anchor.x + inset, y: item.anchor.y - labelHeight / 2, width: item.width, height: labelHeight)
            let best = spots.first { overlap($0, obstacles) == 0 }
                ?? spots.min { overlap($0, obstacles) < overlap($1, obstacles) }
                ?? fallback
            placed.append(best)
            result[item.id] = CGPoint(x: best.midX, y: best.midY)
        }
        return result
    }
}
