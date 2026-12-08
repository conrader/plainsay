import Foundation

private func isUnsafeInsertionScalar(_ scalar: Unicode.Scalar) -> Bool {
    if scalar == "\n" || scalar == "\t" {
        return false
    }
    if scalar.properties.generalCategory == .control {
        return true
    }
    switch scalar.value {
    case 0x061C,          // Arabic Letter Mark (ALM)
         0x200E, 0x200F,  // Bidi direction marks (LRM, RLM)
         0x202A...0x202E, // Bidi embeddings and overrides (LRE, RLE, PDF, LRO, RLO)
         0x2066...0x2069, // Bidi isolates (LRI, RLI, FSI, PDI)
         0xFEFF:          // Byte order mark / zero-width no-break space
        return true
    default:
        return false
    }
}

/// Strips control characters that a terminal or other focused app could
/// interpret specially, right before text is pasted or copied.
///
/// `normalizeTranscript` runs only on raw ASR output and only collapses
/// whitespace; it never sees Polishing's output, which comes back from a
/// remote LLM that is explicitly asked for paragraph breaks (real newlines)
/// and — being a remote text generator, not a fixed local transform — has no
/// guarantee of never emitting a bare ESC, a C0/C1 control byte, or a bidi
/// override sequence. A synthetic ⌘V carries whatever a string contains
/// straight to whatever is focused; into a terminal, a literal `\n` is an
/// Enter keypress and an ESC begins a control sequence the terminal itself
/// will act on.
///
/// `\n` and `\t` survive — real, useful formatting Polishing is asked to
/// produce — along with formatting scalars needed for valid text and emoji
/// (such as ZWJ/ZWNJ and flag tag sequences); C0/C1 control characters and
/// bidi override/isolate controls do not.
public func sanitizeForInsertion(_ text: String) -> String {
    String(
        String.UnicodeScalarView(
            text.unicodeScalars.filter { !isUnsafeInsertionScalar($0) }
        )
    )
}
