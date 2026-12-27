import Foundation

/// A Butterworth filter of the fourth order, for one of the two bands.
private struct BandFilter: Codable, Equatable, Sendable {
    private struct Stage: Codable, Equatable { var b0 = 0.0, b1 = 0.0, a1 = 0.0, a2 = 0.0, z1 = 0.0, z2 = 0.0 }
    private var first: Stage, second: Stage

    init(rate: Double, border: Double, isHigh: Bool) {
        func stage(_ q: Double) -> Stage {
            let w = 2 * Double.pi * border / rate, alpha = sin(w) / (2 * q), a0 = 1 + alpha, side = isHigh ? 1 + cos(w) : 1 - cos(w)
            return Stage(b0: side / 2 / a0, b1: (isHigh ? -side : side) / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
        }
        (first, second) = (stage(0.5412), stage(1.3066))
    }

    mutating func next(_ sample: Double) -> Double { Self.run(&second, Self.run(&first, sample)) }

    private static func run(_ stage: inout Stage, _ x: Double) -> Double {
        let y = stage.b0 * x + stage.z1
        stage.z1 = stage.b1 * x - stage.a1 * y + stage.z2
        stage.z2 = stage.b0 * x - stage.a2 * y
        return y
    }
}

/// The levels of mono sound, in decibels. 0 is the loudest that a file can hold, and -100 stands for no sound at all.
///
/// Short clicks are not sound here: a headset that sends no voice can still send them. So 0.1 seconds are silent when nobody
/// can hear at least half of them, and the loudest half second is measured without its loudest quarter.
public struct SoundMeter: Codable, Equatable, Sendable {
    /// Under this, nobody can hear it.
    static let silence = -65.0
    /// A voice is below it, most of all.
    static let border = 3_000.0
    /// Slices of 10 ms: 0.1 seconds, and half a second.
    private static let slicesOfABlock = 10, slicesOfAWindow = 50

    private let rate: Int, slice: Int
    private var samples = 0, highest: Float = 0, sum = 0.0, silentSlices = 0, zeroSamples = 0
    private var lowPass: BandFilter, highPass: BandFilter
    private var lowSum = 0.0, highSum = 0.0
    /// Of the 10 ms that are not full yet.
    private var sliceSum = 0.0, sliceSamples = 0
    /// Of the last half second.
    private var powers: [Double] = []
    private var loudestPower = 0.0

    public init(rate: Int = OpusDecoder.sampleRate) {
        (self.rate, slice) = (rate, max(1, rate / 100))
        lowPass = BandFilter(rate: Double(rate), border: Self.border, isHigh: false)
        highPass = BandFilter(rate: Double(rate), border: Self.border, isHigh: true)
    }

    public mutating func add(_ sound: [Float]) {
        for value in sound {
            let sample = Double(value), square = sample * sample, low = lowPass.next(sample), high = highPass.next(sample)
            highest = max(highest, abs(value))
            if abs(value) < 0.5 / 32_768 { zeroSamples += 1 }
            (sum, lowSum, highSum) = (sum + square, lowSum + low * low, highSum + high * high)
            (sliceSum, sliceSamples) = (sliceSum + square, sliceSamples + 1)
            if sliceSamples == slice { closeSlice() }
        }
        samples += sound.count
    }

    private mutating func closeSlice() {
        powers.append(sliceSum / Double(sliceSamples))
        (sliceSum, sliceSamples) = (0, 0)
        guard powers.count % Self.slicesOfABlock == 0 else { return }
        if Self.isSilent(powers.suffix(Self.slicesOfABlock)) { silentSlices += Self.slicesOfABlock }
        guard powers.count == Self.slicesOfAWindow else { return }
        loudestPower = max(loudestPower, Self.steady(powers))
        powers.removeFirst(Self.slicesOfABlock) // the next window begins 0.1 seconds later
    }

    private static func isSilent(_ powers: some Collection<Double>) -> Bool {
        powers.filter { decibels(power: $0) >= silence }.count * 2 < max(1, powers.count)
    }
    private static func steady(_ powers: [Double]) -> Double { powers.isEmpty ? 0 : powers.sorted()[powers.count * 3 / 4] }

    public var seconds: TimeInterval { Double(samples) / Double(rate) }
    public var peak: Double { Self.decibels(power: Double(highest * highest)) }
    public var average: Double { mean(sum) }
    /// Of the loudest half second. A shorter sound counts as one.
    public var loudest: Double {
        guard samples < rate / 2 else { return Self.decibels(power: loudestPower) }
        let rest = powers.isEmpty && sliceSamples > 0 ? [sliceSum / Double(sliceSamples)] : powers
        return Self.decibels(power: Self.steady(rest))
    }
    /// Seconds in which nothing can be heard.
    public var silent: TimeInterval { Double(silentSlices * slice) / Double(rate) }
    /// The share of samples that are zero in 16 bits, 0 to 1.
    public var zeros: Double { Double(zeroSamples) / Double(max(1, samples)) }
    /// The average below and above 3 kHz.
    public var low: Double { mean(lowSum) }
    public var high: Double { mean(highSum) }

    /// For the log.
    public var numbers: String { SoundCheck(self, speech: nil).numbers }

    private func mean(_ sum: Double) -> Double { Self.decibels(power: sum / Double(max(1, samples))) }
    static func power(_ sound: [Float]) -> Double { sound.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, sound.count)) }
    static func decibels(power: Double) -> Double { max(-100, 10 * log10(max(power, 1e-10))) }

    /// One buffer of 16 kHz sound.
    static func isSilent(_ sound: [Float]) -> Bool {
        isSilent(stride(from: 0, to: sound.count, by: 160).map { power(Array(sound[$0..<min($0 + 160, sound.count)])) })
    }
}

/// What is in a recording: the levels, and if somebody speaks. Loud is not the same as speech, so both are asked.
public struct SoundCheck: Codable, Equatable, Sendable {
    public enum Result: Sendable {
        case nothing
        /// Nothing but short clicks.
        case clicks
        case quiet, quietSpeech, speech, noSpeech
        /// There is sound, but nobody could look for speech.
        case unknown
    }

    static let quiet = -50.0, click = -45.0, enoughSpeech: TimeInterval = 1.5

    public let seconds: TimeInterval, peak: Double, average: Double, loudest: Double, silent: TimeInterval, zeros: Double, low: Double, high: Double
    /// Seconds with speech. Nil when the classifier did not work.
    public let speech: TimeInterval?

    public init(_ meter: SoundMeter, speech: TimeInterval?) {
        (seconds, peak, average, loudest, silent) = (meter.seconds, meter.peak, meter.average, meter.loudest, meter.silent)
        (zeros, low, high, self.speech) = (meter.zeros, meter.low, meter.high, speech)
    }

    /// For the log.
    public var numbers: String {
        func whole(_ value: Double) -> Int { Int(value.rounded()) }
        return "seconds=\(whole(seconds)) peak-db=\(whole(peak)) average-db=\(whole(average)) loudest-db=\(whole(loudest)) silent-seconds=\(whole(silent))"
            + " zero-percent=\(whole(zeros * 100)) low-db=\(whole(low)) high-db=\(whole(high))" + (speech.map { " speech-seconds=\(whole($0))" } ?? "")
    }

    private var hasSpeech: Bool? { speech.map { $0 >= Self.enoughSpeech } }

    public var result: Result {
        if loudest < SoundMeter.silence { return peak < Self.click ? .nothing : hasSpeech == true ? .quietSpeech : .clicks }
        if loudest < Self.quiet { return hasSpeech == true ? .quietSpeech : .quiet }
        return switch hasSpeech {
        case true?: .speech
        case false?: .noSpeech
        case nil: .unknown
        }
    }
}

/// Finds speech in 16 kHz sound that comes in order.
public protocol SpeechFinder {
    func add(_ samples: [Float]) throws
    /// Seconds with speech.
    func finish() throws -> TimeInterval
}
