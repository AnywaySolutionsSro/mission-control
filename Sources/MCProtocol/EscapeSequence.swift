/// Finds the end of a well-formed terminal escape sequence, so `TextSanitizer.plain`
/// can drop it. A sequence ends at its terminator; it is abandoned (returns `nil`) at
/// end of input, at any C0/C1 control or newline, at a malformed byte, or after
/// `maxScalars` scalars. An abandoned sequence consumes nothing, so only its
/// introducer control is dropped and the text after it stays visible.
enum EscapeSequence {
    typealias Scalars = String.UnicodeScalarView

    static let maxScalars = 64

    private static let escape: UInt32 = 0x1B
    private static let c1ControlSequenceIntroducer: UInt32 = 0x9B
    /// C1 introducers of strings terminated by ST: DCS, SOS, OSC, PM, APC.
    private static let c1StringIntroducers: Set<UInt32> = [0x90, 0x98, 0x9D, 0x9E, 0x9F]
    /// Bytes after ESC that introduce strings: DCS, SOS, OSC, PM, APC.
    private static let escStringIntroducers: Set<Unicode.Scalar> = ["P", "X", "]", "^", "_"]

    static func isIntroducer(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == escape
            || scalar.value == c1ControlSequenceIntroducer
            || c1StringIntroducers.contains(scalar.value)
    }

    /// The index just past the sequence introduced at `start`, or `nil` if it is not
    /// a complete, well-formed sequence.
    static func end(in scalars: Scalars, from start: Scalars.Index) -> Scalars.Index? {
        let introducer = scalars[start].value
        let body = scalars.index(after: start)
        if introducer == c1ControlSequenceIntroducer {
            return controlSequenceEnd(in: scalars, from: body)
        }
        if introducer != escape {
            return stringEnd(in: scalars, from: body)
        }
        guard body < scalars.endIndex else { return nil }
        let next = scalars[body]
        if next == "[" {
            return controlSequenceEnd(in: scalars, from: scalars.index(after: body))
        }
        if escStringIntroducers.contains(next) {
            return stringEnd(in: scalars, from: scalars.index(after: body))
        }
        return shortEscapeEnd(in: scalars, from: body)
    }

    /// CSI: parameter bytes 0x30–0x3F, then intermediates 0x20–0x2F, then a final 0x40–0x7E.
    private static func controlSequenceEnd(in scalars: Scalars, from start: Scalars.Index) -> Scalars.Index? {
        var index = start
        var sawIntermediate = false
        for _ in 0..<maxScalars {
            guard index < scalars.endIndex else { return nil }
            let value = scalars[index].value
            index = scalars.index(after: index)
            switch value {
            case 0x40...0x7E: return index
            case 0x30...0x3F where !sawIntermediate: continue
            case 0x20...0x2F: sawIntermediate = true
            default: return nil
            }
        }
        return nil
    }

    /// ESC with intermediates 0x20–0x2F followed by one final byte 0x30–0x7E.
    private static func shortEscapeEnd(in scalars: Scalars, from start: Scalars.Index) -> Scalars.Index? {
        var index = start
        for _ in 0..<maxScalars {
            guard index < scalars.endIndex else { return nil }
            let value = scalars[index].value
            index = scalars.index(after: index)
            switch value {
            case 0x30...0x7E: return index
            case 0x20...0x2F: continue
            default: return nil
            }
        }
        return nil
    }

    /// A string sequence terminated by BEL, ST (0x9C) or ESC `\`.
    private static func stringEnd(in scalars: Scalars, from start: Scalars.Index) -> Scalars.Index? {
        var index = start
        for _ in 0..<maxScalars {
            guard index < scalars.endIndex else { return nil }
            let value = scalars[index].value
            index = scalars.index(after: index)
            switch value {
            case 0x07, 0x9C:
                return index
            case escape:
                guard index < scalars.endIndex, scalars[index] == "\\" else { return nil }
                return scalars.index(after: index)
            case 0x00..<0x20, 0x7F...0x9F:
                return nil
            default:
                continue
            }
        }
        return nil
    }
}
