import CoreGraphics

/// Distances in steps of 4 points (design section 6.4).
public enum Space {
    public static let s1: CGFloat = 4
    public static let s2: CGFloat = 8
    public static let s3: CGFloat = 12
    public static let s4: CGFloat = 16
    public static let s5: CGFloat = 20
    public static let s6: CGFloat = 24
    public static let s8: CGFloat = 32
}

public enum Radius {
    public static let card: CGFloat = 20
    /// The line that plays, and a selected row.
    public static let line: CGFloat = 14
}
