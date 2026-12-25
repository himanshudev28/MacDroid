import Foundation

/// Numbers from the phone (or from any Quick Share sender) arrive as JSON doubles. `Int(x)` ends the app when `x` is
/// NaN, infinite or outside 64 bits, so anything that came over the wire is converted with these instead. The core
/// already limits what it passes on; this is the second line.
extension Double {
    /// Truncated toward zero like `Int64(_:)`, held to the ends of the range. NaN is 0.
    var clampedInt64: Int64 {
        if isNaN { return 0 }
        // 2^63 is exact as a double; `Int64.max` is not (it rounds up to 2^63, which does not fit).
        if self >= 0x1p63 { return .max }
        if self <= -0x1p63 { return .min }
        return Int64(self)
    }
    var clampedInt: Int { Int(clampedInt64) }
}
