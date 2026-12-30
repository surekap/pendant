import Foundation

/// Where the boxes and lines of a diagram are. It knows only sizes, so it can be tested without a screen.
public struct DiagramLayout: Equatable, Sendable {
    public struct Way: Equatable, Sendable {
        /// Corners of a line. For a curve: its two ends.
        public var points: [CGPoint]
        public var isCurve = false
        /// The place of the words on the line.
        public var label: CGRect?
    }

    public private(set) var size = CGSize.zero
    /// As `Diagram.boxes`.
    public private(set) var boxes: [CGRect]
    /// As `Diagram.lines`.
    public private(set) var ways: [Way] = []

    /// `unit`: 1 for the usual size of the text.
    public init(_ diagram: Diagram, boxes sizes: [CGSize], labels: [CGSize?], unit: CGFloat = 1) {
        boxes = sizes.map { CGRect(origin: .zero, size: $0) }
        switch diagram.kind {
        case .mindMap: map(diagram, labels, unit)
        case .steps: steps(diagram, labels, unit)
        }
        // Everything begins at zero, with some ground around it.
        let all = boxes + ways.flatMap { way in way.points.map { CGRect(origin: $0, size: .zero) } + [way.label].compactMap { $0 } }
        let edge = 8 * unit, left = (all.map(\.minX).min() ?? 0) - edge, top = (all.map(\.minY).min() ?? 0) - edge
        size = CGSize(width: (all.map(\.maxX).max() ?? 0) + edge - left, height: (all.map(\.maxY).max() ?? 0) + edge - top)
        boxes = boxes.map { $0.offsetBy(dx: -left, dy: -top) }
        ways = ways.map { way in Way(points: way.points.map { CGPoint(x: $0.x - left, y: $0.y - top) }, isCurve: way.isCurve, label: way.label?.offsetBy(dx: -left, dy: -top)) }
    }

    // MARK: A mind map: from the left to the right

    private mutating func map(_ diagram: Diagram, _ labels: [CGSize?], _ unit: CGFloat) {
        var children = [[Int]](repeating: [], count: boxes.count), columns: [[Int]] = [diagram.beginnings]
        for line in diagram.lines { children[line.from].append(line.to) }
        while let next = columns.last?.flatMap({ children[$0] }), !next.isEmpty { columns.append(next) }
        var left: CGFloat = 0
        for (place, column) in columns.enumerated() {
            for box in column { boxes[box].origin.x = left }
            let words = place + 1 < columns.count ? diagram.lines.indices.filter { column.contains(diagram.lines[$0].from) }.compactMap { labels[$0]?.width }.max() : nil
            left += (column.map { boxes[$0].width }.max() ?? 0) + 36 * unit + (words ?? 0)
        }
        let gap = 10 * unit
        /// A box is in the middle of what comes from it. Gives the end of its part. At most 60 deep.
        func put(_ box: Int, _ top: CGFloat, _ all: inout [CGRect]) -> CGFloat {
            var end = top
            for child in children[box] { end = put(child, end, &all) + gap }
            if !children[box].isEmpty { end -= gap }
            let height = all[box].height, extra = max(0, height - (end - top))
            if extra > 0 { shift(children[box], extra / 2, &all) }
            all[box].origin.y = (top + end + extra) / 2 - height / 2
            return end + extra
        }
        func shift(_ some: [Int], _ by: CGFloat, _ all: inout [CGRect]) {
            for box in some {
                all[box].origin.y += by
                shift(children[box], by, &all)
            }
        }
        var top: CGFloat = 0, all = boxes
        for box in diagram.beginnings { top = put(box, top, &all) + gap * 2 }
        boxes = all
        ways = diagram.lines.enumerated().map { place, line in
            let from = CGPoint(x: all[line.from].maxX, y: all[line.from].midY), to = CGPoint(x: all[line.to].minX, y: all[line.to].midY)
            let label = labels[place].map { CGRect(x: to.x - $0.width - 8 * unit, y: to.y - $0.height / 2, width: $0.width, height: $0.height) }
            return Way(points: [from, to], isCurve: true, label: label)
        }
    }

    // MARK: Steps: from the top down

    /// The lines go only between the rows and beside all boxes, so they never cross a box.
    private mutating func steps(_ diagram: Diagram, _ labels: [CGSize?], _ unit: CGFloat) {
        let rows = diagram.layers, across = 24 * unit
        var row = [Int](repeating: 0, count: boxes.count)
        for (place, some) in rows.enumerated() { for box in some { row[box] = place } }
        for some in rows {
            var x = -(some.reduce(0) { $0 + boxes[$1].width } + across * CGFloat(some.count - 1)) / 2
            for box in some {
                boxes[box].origin.x = x
                x += boxes[box].width + across
            }
        }
        // Several lines at one box do not begin or end at one point.
        let outs = Dictionary(grouping: diagram.lines.indices) { diagram.lines[$0].from }, ins = Dictionary(grouping: diagram.lines.indices) { diagram.lines[$0].to }
        func x(_ line: Int, _ box: Int, _ all: [Int]) -> CGFloat {
            let step = min(16 * unit, boxes[box].width * 0.8 / CGFloat(max(1, all.count)))
            return boxes[box].midX + (CGFloat(all.firstIndex(of: line)!) - CGFloat(all.count - 1) / 2) * step
        }
        struct Track { var line: Int, isIn: Bool, height: CGFloat }
        /// `tracks[n]`: the space above the row n. The last one is below all rows.
        var tracks = [[Track]](repeating: [], count: rows.count + 1), ends: [(from: CGFloat, to: CGFloat, lane: CGFloat?)] = [], lanes = 0
        let right = (boxes.map(\.maxX).max() ?? 0) + 16 * unit
        for (place, line) in diagram.lines.enumerated() {
            let isNext = row[line.to] == row[line.from] + 1
            ends.append((x(place, line.from, outs[line.from]!), x(place, line.to, ins[line.to]!), isNext ? nil : right + CGFloat(lanes) * 12 * unit))
            tracks[row[line.from] + 1].append(Track(line: place, isIn: false, height: max(10 * unit, (labels[place]?.height ?? 0) + 4 * unit)))
            if !isNext {
                tracks[row[line.to]].append(Track(line: place, isIn: true, height: 10 * unit))
                lanes += 1
            }
        }
        var y: CGFloat = 0, outAt = [CGFloat](repeating: 0, count: diagram.lines.count), inAt = outAt
        for place in 0...rows.count {
            if !tracks[place].isEmpty { y += 8 * unit }
            for track in tracks[place] {
                if track.isIn { inAt[track.line] = y + track.height / 2 } else { outAt[track.line] = y + track.height / 2 }
                y += track.height
            }
            guard place < rows.count else { break }
            // The head of an arrow needs its place.
            if !tracks[place].isEmpty { y += 12 * unit } else if place > 0 { y += 24 * unit }
            let height = rows[place].map { boxes[$0].height }.max() ?? 0
            for box in rows[place] { boxes[box].origin.y = y + (height - boxes[box].height) / 2 }
            y += height
        }
        ways = diagram.lines.enumerated().map { place, line in
            let (from, to, lane) = ends[place], start = CGPoint(x: from, y: boxes[line.from].maxY), end = CGPoint(x: to, y: boxes[line.to].minY)
            var points = [start]
            if let lane {
                points += [CGPoint(x: from, y: outAt[place]), CGPoint(x: lane, y: outAt[place]), CGPoint(x: lane, y: inAt[place]), CGPoint(x: to, y: inAt[place])]
            } else if abs(from - to) > 0.5 { points += [CGPoint(x: from, y: outAt[place]), CGPoint(x: to, y: outAt[place])] }
            points.append(end)
            let middle = lane == nil ? (from + to) / 2 : from + min(40 * unit, (lane! - from) / 2)
            let label = labels[place].map { CGRect(x: middle - $0.width / 2, y: outAt[place] - $0.height / 2, width: $0.width, height: $0.height) }
            return Way(points: points, label: label)
        }
    }
}
