import Foundation

/// Result of normalising one event name or property key.
enum NormaliseResult: Equatable {
    case kept(String)
    /// `reason` is one of the contract's reason codes (`invalid_characters`,
    /// `starts_with_digit`, `empty`, `too_long`).
    case dropped(reason: String)
}

/// Client-side normalisation for USER event names and property keys (FX-578).
///
/// The same rule is implemented on the server and in every SDK and is tested
/// against `_docs/sdk/events/normalisation-cases.json` (copied into
/// `Tests/BeaconstatTests/Fixtures`). Reserved `_bcs.*` names are produced by
/// the SDK itself and never routed through `normalise`.
///
/// Lengths count UTF-16 code units and every ordering is UTF-16 code-unit
/// order, never `String <` (which is Unicode-aware and would disagree with the
/// other implementations).
enum EventValidation {
    static let reservedPrefix = "_bcs."
    static let maxNameLength = 100

    private static let boundaryRuns = try! NSRegularExpression(pattern: "([A-Z]+)([A-Z][a-z])")
    private static let boundaryCamel = try! NSRegularExpression(pattern: "([a-z0-9])([A-Z])")
    private static let repeatedUnderscores = try! NSRegularExpression(pattern: "_+")

    static func hasReservedPrefix(_ s: String) -> Bool {
        s.utf8.starts(with: reservedPrefix.utf8)
    }

    /// `a` sorts before `b` in UTF-16 code-unit order.
    static func utf16Less(_ a: String, _ b: String) -> Bool {
        a.utf16.lexicographicallyPrecedes(b.utf16)
    }

    static func normalise(_ raw: String) -> NormaliseResult {
        let trimmed = trimWhitespace(raw)
        guard trimmed.unicodeScalars.allSatisfy(isAllowedScalar) else {
            return .dropped(reason: "invalid_characters")
        }
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            .map { normaliseSegment(String($0)) }
            .filter { !$0.isEmpty }
        if segments.isEmpty { return .dropped(reason: "empty") }
        if segments.contains(where: { $0.first.map { ("0"..."9").contains($0) } ?? false }) {
            return .dropped(reason: "starts_with_digit")
        }
        let value = segments.joined(separator: ".")
        if value.utf16.count > maxNameLength { return .dropped(reason: "too_long") }
        return .kept(value)
    }

    /// Processing order (identical in every SDK): (1) drop keys invalid as
    /// written, (2) normalise the rest, (3) resolve collisions by original-key
    /// order, (4) cap by normalised-key order. `dropped` is sorted by original
    /// key and `renamed` by `from`, so the result never depends on dictionary
    /// iteration order. (`invalid_value` cannot occur: values are `String`.)
    static func normaliseKeyMap(
        _ input: [String: String],
        isReservedKeyAllowed: (String) -> Bool,
        maxKeys: Int = 50,
        maxValueLength: Int = 1024
    ) -> (output: [String: String],
          dropped: [(key: String, reason: String)],
          renamed: [(from: String, to: String)]) {
        var dropped: [(key: String, reason: String)] = []
        var candidates: [(original: String, normalised: String, value: String)] = []

        for (original, value) in input {
            let reserved = hasReservedPrefix(original)
            if reserved && !isReservedKeyAllowed(original) {
                dropped.append((original, "reserved_key_not_allowed")); continue
            }
            if value.utf16.count > maxValueLength {
                dropped.append((original, "value_too_long")); continue
            }
            if reserved {
                candidates.append((original, original, value)); continue
            }
            switch normalise(original) {
            case .dropped(let reason): dropped.append((original, reason))
            case .kept(let name): candidates.append((original, name, value))
            }
        }

        // Collisions: the smallest original key wins.
        candidates.sort { utf16Less($0.original, $1.original) }
        var winners: [String: (original: String, normalised: String, value: String)] = [:]
        for c in candidates {
            if winners[c.normalised] != nil {
                dropped.append((c.original, "duplicate_after_normalising"))
            } else {
                winners[c.normalised] = c
            }
        }

        // Cap, by normalised key order.
        let survivors = winners.values.sorted { utf16Less($0.normalised, $1.normalised) }
        let kept = Array(survivors.prefix(maxKeys))
        for c in survivors.dropFirst(maxKeys) { dropped.append((c.original, "too_many_keys")) }

        dropped.sort { utf16Less($0.key, $1.key) }
        var output: [String: String] = [:]
        for c in kept { output[c.normalised] = c.value }
        return (
            output,
            dropped,
            kept.filter { $0.normalised != $0.original }
                .map { (from: $0.original, to: $0.normalised) }
                .sorted { utf16Less($0.from, $1.from) }
        )
    }

    // MARK: - Helpers

    /// `[A-Za-z0-9_\- .]`
    private static func isAllowedScalar(_ s: Unicode.Scalar) -> Bool {
        guard let a = UInt8(exactly: s.value) else {
            return false
        }
        switch a {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        default:
            return a == UInt8(ascii: "_") || a == UInt8(ascii: "-")
                || a == UInt8(ascii: " ") || a == UInt8(ascii: ".")
        }
    }

    /// Input is ASCII `[A-Za-z0-9_\- ]` here.
    private static func normaliseSegment(_ seg: String) -> String {
        var s = replace(boundaryRuns, in: seg, with: "$1_$2")
        s = replace(boundaryCamel, in: s, with: "$1_$2")
        s = String(s.map { $0 == "-" || $0 == " " ? "_" : $0 })
        s = s.lowercased()
        s = replace(repeatedUnderscores, in: s, with: "_")
        if s.hasPrefix("_") { s.removeFirst() }
        if s.hasSuffix("_") { s.removeLast() }
        return s
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                       withTemplate: template)
    }

    /// JavaScript `String.prototype.trim` whitespace, so Swift and the server
    /// agree on what "surrounding whitespace" is (Foundation's set also trims
    /// U+0085 and misses U+FEFF).
    private static func isJSWhitespace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029,
             0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func trimWhitespace(_ s: String) -> String {
        var scalars = Substring(s).unicodeScalars
        while let f = scalars.first, isJSWhitespace(f) { scalars.removeFirst() }
        while let l = scalars.last, isJSWhitespace(l) { scalars.removeLast() }
        return String(scalars)
    }
}

/// Sanitizer for host-supplied scalars that land on **reserved** `_bcs.apple.*`
/// dimensions: a quick-action `type`, a widget `kind`/`family`, a push
/// `category`/`actionId` (M2).
///
/// These bypassed `track()`'s validation entirely and went onto the wire
/// verbatim. That matters because dynamic quick actions and widget deep links
/// conventionally encode their *target* in the identifier —
/// `UIApplicationShortcutItem(type: "openChat:user@example.com")`,
/// `"openDoc:\(documentUUID)"` — which made a reserved dimension both a PII
/// channel and unbounded in cardinality. The deep-link path already refused to
/// carry anything but a scheme and a host; this is the same rule for the rest
/// of the entry-point family.
///
/// A reserved dimension is a *label*: short, low-cardinality, safe to group by.
/// So:
///
/// 1. Truncate at the first structural delimiter (`:` `/` `?` `#`). Everything
///    before it is the action; everything after it is the instance.
/// 2. Trim surrounding whitespace.
/// 3. Reject what is left unless it is a non-empty ASCII label of at most 64
///    characters drawn from `A-Z a-z 0-9 . _ -`.
///
/// Rejection drops the *property*, never the event: "the app was opened from a
/// quick action" is the signal worth reporting, and the SDK should not silently
/// substitute a mangled label for a real one.
///
/// Not applied to `_bcs.apple.url_scheme` / `url_host`, which the SDK derives
/// itself from `URL` components and which legitimately contain non-ASCII (IDN)
/// hosts.
enum ReservedValue {
    /// Longest label kept. Real quick-action types, widget kinds and
    /// notification categories are reverse-DNS identifiers well inside this;
    /// anything longer is carrying a payload.
    static let maxLength = 64

    private static let delimiters: Set<Character> = [":", "/", "?", "#"]

    static func sanitize(_ raw: String) -> String? {
        let head = raw.prefix { !delimiters.contains($0) }
        let label = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= maxLength, label.allSatisfy(isLabelCharacter) else {
            return nil
        }
        return label
    }

    private static func isLabelCharacter(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        switch ascii {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        default:
            return c == "." || c == "_" || c == "-"
        }
    }
}
