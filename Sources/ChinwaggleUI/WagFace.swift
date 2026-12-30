import SwiftUI

/// The shapes of Wag, in a space of 120 by 100 points. All of them are our own drawings.
enum WagFace {
    static let size = CGSize(width: 120, height: 100)
    /// Where the chin turns.
    static let joint = UnitPoint(x: 38 / 120, y: 62 / 100)

    struct Body: Shape {
        func path(in rect: CGRect) -> Path {
            let x = rect.width / 120, y = rect.height / 100
            return Path(roundedRect: CGRect(x: 10 * x, y: 4 * y, width: 100 * x, height: 70 * y), cornerRadius: 35 * min(x, y), style: .circular)
        }
    }

    /// The tail of the speech bubble. It is the chin, and it wags.
    struct Chin: Shape {
        func path(in rect: CGRect) -> Path {
            let x = rect.width / 120, y = rect.height / 100
            var path = Path()
            path.move(to: CGPoint(x: 24 * x, y: 56 * y))
            path.addCurve(to: CGPoint(x: 8 * x, y: 96 * y), control1: CGPoint(x: 26 * x, y: 78 * y), control2: CGPoint(x: 20 * x, y: 88 * y))
            path.addCurve(to: CGPoint(x: 56 * x, y: 68 * y), control1: CGPoint(x: 30 * x, y: 96 * y), control2: CGPoint(x: 46 * x, y: 86 * y))
            path.closeSubpath()
            return path
        }
    }

    /// A curve for a closed eye (`up` false), a glad eye (`up` true) or a smile.
    struct Arc: Shape {
        var from: CGPoint, to: CGPoint, bend: CGFloat
        func path(in rect: CGRect) -> Path {
            let x = rect.width / 120, y = rect.height / 100
            var path = Path()
            path.move(to: CGPoint(x: from.x * x, y: from.y * y))
            path.addQuadCurve(to: CGPoint(x: to.x * x, y: to.y * y), control: CGPoint(x: (from.x + to.x) / 2 * x, y: ((from.y + to.y) / 2 + bend) * y))
            return path
        }
    }
}

/// Wag in one colour, for a place that takes only a template picture, as the menu bar of the Mac: the speech bubble
/// with its chin, and the waveform cut out.
public struct WagGlyph: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let x = rect.width / 120, y = rect.height / 100
        var path = WagFace.Body().path(in: rect).union(WagFace.Chin().path(in: rect))
        var holes = Path()
        // No eyes: at the size of the menu bar, eyes above bars look like a skull. The waveform alone is the app icon.
        for (place, high) in [14.0, 30, 20, 34, 16].enumerated() {
            holes.addRoundedRect(in: CGRect(x: (33 + Double(place) * 12) * x, y: (39 - high / 2) * y, width: 7 * x, height: high * y), cornerSize: CGSize(width: 3.5 * x, height: 3.5 * x))
        }
        path = path.subtracting(holes)
        return path.offsetBy(dx: rect.minX, dy: rect.minY)
    }
}
