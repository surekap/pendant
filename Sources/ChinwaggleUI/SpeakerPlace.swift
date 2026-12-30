import Foundation

/// The place of a speaker in the list of speaker colours. It comes from the label alone ("Speaker 2"), so that a long
/// transcript needs no search, and a speaker keeps the colour when a person gives a name.
public enum SpeakerPlace {
    public static func of(label: String) -> Int {
        let digits = label.reversed().prefix { $0.isASCII && $0.isNumber }.reversed()
        if let number = Int(String(digits)), number > 0 { return number - 1 }
        return label.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 9_973 }
    }
}
