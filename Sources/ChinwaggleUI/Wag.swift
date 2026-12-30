import SwiftUI

/// Wag, the chinwaggler: the lime speech bubble of the app icon. Its tail is its chin, and its mouth is the waveform.
/// Wag is decoration for VoiceOver: the text next to it says the state. With Reduce Motion, Wag is a still picture.
public struct Wag: View {
    private let mood: WagMood
    private let level: Double?
    private let size: CGFloat
    private let seat: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var swing = 0.0
    @State private var blinks = false

    /// - Parameters:
    ///   - level: the sound level from 0 to 1 while sound arrives. The mouth follows it.
    ///   - size: the width of Wag in points.
    ///   - seat: a forest green ground behind Wag. A light screen needs it: lime on paper is hard to see.
    public init(mood: WagMood, level: Double? = nil, size: CGFloat = 44, seat: Bool = false) {
        self.mood = mood
        self.level = level
        self.size = size
        self.seat = seat
    }

    public var body: some View {
        let height = size * WagFace.size.height / WagFace.size.width
        ZStack {
            WagFace.Chin().fill(Color.lookLime).rotationEffect(.degrees(mood.chinAngle + swing), anchor: WagFace.joint)
            WagFace.Body().fill(Color.lookLime)
            eyes.scaleEffect(x: 1, y: blinks ? 0.1 : 1, anchor: UnitPoint(x: 0.5, y: 0.34))
            mouth
            extra
        }
        .frame(width: size, height: height)
        .padding(seat ? size * 0.22 : 0)
        .background { if seat { RoundedRectangle(cornerRadius: size * 0.46, style: .continuous).fill(Color.lookForest) } }
        .accessibilityHidden(true)
        .animation(LookMotion.change(.normal, reduce: reduce), value: mood)
        .task(id: mood) { await wag() }
        .task(id: reduce) { await blink() }
    }

    private var unit: CGFloat { size / 120 }
    private var ink: Color { .lookDeepForest }
    private func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * unit, y: y * unit) }

    @ViewBuilder private var eyes: some View {
        switch mood {
        case .listening:
            ForEach([45.0, 75.0], id: \.self) { x in
                Circle().fill(ink).frame(width: 15 * unit).position(place(x, 33))
                Circle().fill(.white).frame(width: 4.8 * unit).position(place(x + 2.5, 30.5))
            }
        case .macWrites:
            ForEach([45.0, 75.0], id: \.self) { x in
                Circle().fill(.white).frame(width: 14 * unit).position(place(x, 33))
                Circle().fill(ink).frame(width: 7.2 * unit).position(place(x + 3, 30))
            }
        case .noDevice:
            ForEach([45.0, 75.0], id: \.self) { x in
                WagFace.Arc(from: CGPoint(x: x - 6, y: 35), to: CGPoint(x: x + 6, y: 35), bend: 5).stroke(ink, style: .init(lineWidth: 3.4 * unit, lineCap: .round))
            }
        case .done:
            ForEach([45.0, 75.0], id: \.self) { x in
                WagFace.Arc(from: CGPoint(x: x - 6, y: 36), to: CGPoint(x: x + 6, y: 36), bend: -8).stroke(ink, style: .init(lineWidth: 3.6 * unit, lineCap: .round))
            }
        case .macNotReached:
            Ellipse().fill(ink).frame(width: 9 * unit, height: 10 * unit).position(place(45, 35))
            Circle().fill(ink).frame(width: 14 * unit).position(place(75, 33))
            WagFace.Arc(from: CGPoint(x: 68, y: 21), to: CGPoint(x: 82, y: 17), bend: 0).stroke(ink, style: .init(lineWidth: 3.2 * unit, lineCap: .round))
        case .hello, .live, .hush:
            ForEach([45.0, 75.0], id: \.self) { x in
                Ellipse().fill(ink).frame(width: 10 * unit, height: 12 * unit).position(place(x, 34))
            }
        }
    }

    @ViewBuilder private var mouth: some View {
        let bars = mood.bars(level: level)
        if !bars.isEmpty {
            HStack(spacing: 4 * unit) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, high in
                    Capsule().fill(ink).frame(width: 5 * unit, height: (5 + 19 * high) * unit)
                }
            }
            .position(place(60, 57))
            .animation(LookMotion.change(.small, reduce: reduce), value: bars)
        } else if mood == .done {
            WagFace.Arc(from: CGPoint(x: 47, y: 52), to: CGPoint(x: 73, y: 52), bend: 12).stroke(ink, style: .init(lineWidth: 4 * unit, lineCap: .round))
        } else {
            WagFace.Arc(from: CGPoint(x: 46, y: 56), to: CGPoint(x: 74, y: 56), bend: 0).stroke(ink, style: .init(lineWidth: 4 * unit, lineCap: .round))
        }
    }

    @ViewBuilder private var extra: some View {
        if mood == .noDevice {
            Text("z").font(.system(size: 17 * unit, weight: .semibold, design: .serif)).foregroundStyle(Color.lookLime).position(place(104, 6))
            Text("z").font(.system(size: 12 * unit, weight: .semibold, design: .serif)).foregroundStyle(Color.lookLime).position(place(114, -2))
        } else if mood == .macNotReached {
            Text("?").font(.system(size: 22 * unit, weight: .semibold, design: .serif)).foregroundStyle(Color.lookLime).position(place(108, 6))
        }
    }

    /// Two wags when Wag gets a mood that wags.
    private func wag() async {
        guard mood.wags, LookMotion.repeats(reduce: reduce) else { return swing = 0 }
        for angle in [-12.0, 9, -12, 0] {
            withAnimation(.spring(duration: 0.22, bounce: 0.35)) { swing = angle }
            try? await Task.sleep(for: .milliseconds(140))
            if Task.isCancelled { return swing = 0 }
        }
    }

    /// A blink every 4 to 7 seconds. SwiftUI ends this task when Wag leaves the screen.
    private func blink() async {
        blinks = false
        guard LookMotion.repeats(reduce: reduce) else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Double.random(in: 4...7)))
            if Task.isCancelled { return }
            withAnimation(.easeIn(duration: 0.06)) { blinks = true }
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation(.easeOut(duration: 0.06)) { blinks = false }
        }
    }
}
