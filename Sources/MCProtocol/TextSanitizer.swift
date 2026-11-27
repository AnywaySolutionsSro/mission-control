/// Turns untrusted text into inert, single-line plain text for cards and headlines.
public enum TextSanitizer {
    private typealias Scanner = String.UnicodeScalarView.Iterator

    private static let ellipsis = "…"
    private static let bidiControls: [ClosedRange<UInt32>] = [0x202A...0x202E, 0x2066...0x2069]
    /// C1 introducers of string sequences terminated by ST: DCS, SOS, OSC, PM, APC.
    private static let c1StringIntroducers: Set<UInt32> = [0x90, 0x98, 0x9D, 0x9E, 0x9F]
    /// Bytes after ESC that introduce string sequences: DCS, SOS, OSC, PM, APC.
    private static let escStringIntroducers: Set<Unicode.Scalar> = ["P", "X", "]", "^", "_"]

    /// Strips ANSI CSI/OSC/DCS sequences, C0/C1 controls and bidi override/isolate
    /// scalars, collapses whitespace runs to one space and trims the ends. Text longer
    /// than `maxLength` characters keeps its first `maxLength` characters plus `…`.
    public static func plain(_ s: String, maxLength: Int) -> String {
        let cleaned = stripControls(s)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(max(maxLength, 0))) + ellipsis
    }

    private static func stripControls(_ s: String) -> String {
        var output = String.UnicodeScalarView()
        var scanner = s.unicodeScalars.makeIterator()
        while let scalar = scanner.next() {
            if scalar.value == 0x1B {
                skipEscape(&scanner)
            } else if scalar.value == 0x9B {
                skipCSI(&scanner)
            } else if c1StringIntroducers.contains(scalar.value) {
                skipString(&scanner)
            } else if scalar.properties.isWhitespace {
                output.append(" ")
            } else if !isDropped(scalar) {
                output.append(scalar)
            }
        }
        return String(output)
    }

    private static func isDropped(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20
            || (0x7F...0x9F).contains(scalar.value)
            || bidiControls.contains { $0.contains(scalar.value) }
    }

    /// Consumes the rest of an ESC sequence: CSI, a string sequence, or
    /// intermediate bytes followed by one final byte.
    private static func skipEscape(_ scanner: inout Scanner) {
        while let next = scanner.next() {
            if next == "[" {
                skipCSI(&scanner)
                return
            }
            if escStringIntroducers.contains(next) {
                skipString(&scanner)
                return
            }
            guard (0x20...0x2F).contains(next.value) else { return }
        }
    }

    /// Consumes CSI parameters and intermediates up to the final byte (0x40–0x7E).
    private static func skipCSI(_ scanner: inout Scanner) {
        while let next = scanner.next(), !(0x40...0x7E).contains(next.value) {}
    }

    /// Consumes a string sequence up to BEL, ST (0x9C) or ESC (plus the byte after it).
    private static func skipString(_ scanner: inout Scanner) {
        while let next = scanner.next() {
            switch next.value {
            case 0x07, 0x9C:
                return
            case 0x1B:
                _ = scanner.next()
                return
            default:
                continue
            }
        }
    }
}
