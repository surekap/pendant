import SwiftUI

/// The welcome tour: one step on the screen, a main button, and "Skip for now" on every step.
/// `act` runs for a step with an action. Call its `done` when the person finished it, and the tour goes on.
public struct TourView: View {
    private let steps: [TourStep]
    private let act: (TourStep, _ done: @escaping () -> Void) -> Void
    private let finish: (_ later: [String]) -> Void
    private let walk: Double?
    @State private var progress: TourProgress
    @State private var forward = true
    @AppStorage(WagSwitch.key) private var showsWag = true
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.dynamicTypeSize) private var typeSize

    /// `walk`: seconds on each step before the tour goes on by itself, for a video. Nil for a person.
    public init(steps: [TourStep], startAt: String? = nil, walk: Double? = nil, act: @escaping (TourStep, _ done: @escaping () -> Void) -> Void = { _, done in done() }, finish: @escaping (_ later: [String]) -> Void) {
        self.steps = steps
        self.act = act
        self.finish = finish
        self.walk = walk
        _progress = State(initialValue: TourProgress(ids: steps.map(\.id), startAt: startAt))
    }

    private var step: TourStep? { steps.first { $0.id == progress.current } }

    public var body: some View {
        Group {
            if let step {
                #if os(macOS)
                HStack(spacing: 0) {
                    stage(step).frame(width: 260).frame(maxHeight: .infinity).background(Color.lookForest)
                    VStack(spacing: 0) { page(step); controls(step) }.padding(Space.s8)
                }
                .frame(width: 760, height: 500)
                #else
                VStack(spacing: 0) {
                    top
                    ScrollView {
                        VStack(spacing: Space.s6) {
                            if !typeSize.isAccessibilitySize || step.isPlain == false { stage(step) }
                            page(step)
                        }
                        .padding(.horizontal, Space.s6)
                        .padding(.bottom, Space.s6)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    controls(step).padding(.horizontal, Space.s6).padding(.bottom, Space.s4)
                }
                #endif
            }
        }
        .background(Color.lookGround)
        .onChange(of: progress.isFinished) { _, finished in if finished { finish(progress.later) } }
        .task {
            guard let walk else { return }
            while !Task.isCancelled, !progress.isLast {
                try? await Task.sleep(for: .seconds(walk))
                move { $0.next() }
            }
        }
    }

    #if !os(macOS)
    private var top: some View {
        HStack {
            Button { move { $0.back() } } label: { Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 44, height: 44) }
                .foregroundStyle(Color.lookInk)
                .opacity(progress.isFirst ? 0 : 1)
                .disabled(progress.isFirst)
                .accessibilityLabel("Back")
            Spacer()
            dots
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, Space.s2)
    }
    #endif

    private var dots: some View {
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { place, _ in
                Capsule().fill(place == progress.index ? Color.lookPrimary : Color.lookLine).frame(width: place == progress.index ? 18 : 6, height: 6)
            }
        }
        .animation(LookMotion.change(.normal, reduce: reduce), value: progress.index)
        .accessibilityElement()
        .accessibilityLabel("Step \(progress.index + 1) of \(steps.count)")
    }

    /// Wag, and what Wag says. A plain step shows a small, silent Wag, and nothing when Wag is off.
    @ViewBuilder private func stage(_ step: TourStep) -> some View {
        if showsWag {
            VStack(spacing: Space.s4) {
                if let says = step.wagSays, !step.isPlain {
                    Text(says)
                        .font(.headline)
                        .foregroundStyle(Color.lookDeepForest)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Space.s4)
                        .padding(.vertical, Space.s3)
                        .background(Color.lookLime, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .transition(.opacity)
                        .id(step.id)
                }
                #if os(macOS)
                Wag(mood: step.mood, size: step.isPlain ? 72 : 132)
                #else
                Wag(mood: step.mood, size: step.isPlain ? 56 : 120, seat: true)
                #endif
            }
            .padding(.top, Space.s4)
            .frame(maxWidth: .infinity)
        }
    }

    private func page(_ step: TourStep) -> some View {
        VStack(alignment: .leading, spacing: Space.s5) {
            Text(step.title).font(.lookTitle(.section)).foregroundStyle(Color.lookInk).accessibilityAddTraits(.isHeader)
            ForEach(step.lines, id: \.text) { line in
                HStack(alignment: .firstTextBaseline, spacing: Space.s3) {
                    Image(systemName: line.symbol).font(.body.weight(.medium)).foregroundStyle(Color.lookPrimary).frame(minWidth: 26).accessibilityHidden(true)
                    Text(line.text).font(.body).foregroundStyle(Color.lookInk)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .id(step.id)
        .transition(reduce ? .opacity : .asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity), removal: .opacity))
    }

    @ViewBuilder private func controls(_ step: TourStep) -> some View {
        #if os(macOS)
        HStack {
            dots
            Spacer()
            if !progress.isFirst { Button("Back") { move { $0.back() } }.buttonStyle(.lookQuiet) }
            if !progress.isLast { Button("Skip for now") { move { $0.skip() } }.buttonStyle(.lookQuiet) }
            Button(step.button) { main(step) }.buttonStyle(.lookMainCompact).keyboardShortcut(.defaultAction)
        }
        #else
        VStack(spacing: Space.s1) {
            Button(step.button) { main(step) }.buttonStyle(.lookMain)
            Button(progress.isLast ? "Close" : "Skip for now") { move { $0.skip() } }.buttonStyle(.lookQuiet).frame(minHeight: 44)
        }
        #endif
    }

    private func main(_ step: TourStep) {
        guard step.hasAction else { return move { $0.next() } }
        act(step) { move { $0.next() } }
    }

    private func move(_ change: (inout TourProgress) -> Void) {
        var next = progress
        change(&next)
        forward = next.index >= progress.index
        withAnimation(LookMotion.change(.large, reduce: reduce)) { progress = next }
    }
}
