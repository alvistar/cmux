import Foundation

/// Iterative syntax preflight for raw JSON carried inside hook payloads.
/// Foundation's JSONSerialization is still the grammar authority, but this
/// keeps deeply nested or token-heavy input out of its recursive parser.
enum WorkstreamJSONGuard {
    static let maximumDepth = 64
    static let maximumTokens = 200_000

    static func isBounded(_ data: Data, maximumBytes: Int) -> Bool {
        guard !data.isEmpty,
              maximumBytes > 0,
              data.count <= maximumBytes else { return false }

        var stack: [UInt8] = []
        stack.reserveCapacity(maximumDepth)
        var inString = false
        var escaped = false
        var unicodeDigits = 0
        var tokens = 0

        for byte in data {
            if inString {
                if unicodeDigits > 0 {
                    guard isHex(byte) else { return false }
                    unicodeDigits -= 1
                } else if escaped {
                    if byte == 0x75 { // `u`
                        unicodeDigits = 4
                    } else {
                        guard byte == 0x22 || byte == 0x5C || byte == 0x2F
                            || byte == 0x62 || byte == 0x66 || byte == 0x6E
                            || byte == 0x72 || byte == 0x74 else { return false }
                    }
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                } else {
                    guard byte >= 0x20 else { return false }
                }
                continue
            }

            switch byte {
            case 0x22: // `"`
                inString = true
                tokens += 1
            case 0x7B, 0x5B: // `{`, `[`
                stack.append(byte)
                tokens += 1
                guard stack.count <= maximumDepth else { return false }
            case 0x7D, 0x5D: // `}`, `]`
                guard let opener = stack.popLast(),
                      (opener == 0x7B && byte == 0x7D)
                          || (opener == 0x5B && byte == 0x5D) else {
                    return false
                }
                tokens += 1
            case 0x20, 0x09, 0x0A, 0x0D:
                continue
            default:
                tokens += 1
            }
            guard tokens <= maximumTokens else { return false }
        }

        return !inString && !escaped && unicodeDigits == 0 && stack.isEmpty
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x46)
            || (byte >= 0x61 && byte <= 0x66)
    }
}
