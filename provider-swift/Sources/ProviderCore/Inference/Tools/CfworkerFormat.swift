// Copyright © 2026 Eigen Labs.
//
// JSON Schema `format` checks as OpenRouter's tool-call validator,
// `@cfworker/json-schema` (`src/format.ts`, https://github.com/cfworker/cfworker,
// MIT; its portions derived from Ajv, https://github.com/ajv-validator/ajv,
// MIT), runs them. Each check cites the
// line of format.ts it ports. Its expressions are JavaScript regexes: without
// the `u` flag they read UTF-16 code units, `\d` is ASCII, `$` is the end of
// the input, `.` excludes only \n \r U+2028 U+2029, `\s` is JavaScript's
// whitespace, and `i` never matches a non-ASCII character to an ASCII letter.
// The checks are hand-written and linear (format.ts's `url` expression
// backtracks badly as a regex), so no input can stall the check.

import Foundation

enum CfworkerFormat {
    /// `format.ts` lines 68-86: the verdict for a format in its table, nil for
    /// one it does not check here (unknown, and `regex`, which compiles the
    /// string as a JavaScript `u` regex: not ported).
    static func satisfied(_ value: String, format: String) -> Bool? {
        let s = Array(value.utf16)
        switch format {
        case "date": return date(s[...])
        case "time": return time(full: true, s[...])
        case "date-time": return dateTime(s)
        case "duration": return duration(s)
        case "uri": return uri(s)
        case "uri-reference": return uriReference(s)
        case "uri-template": return uriTemplate(s)
        case "url": return url(Array(value.unicodeScalars))
        case "email": return email(s)
        case "hostname": return hostname(s[...])
        case "ipv4": return ipv4(s[...], leadingZeros: true)
        case "ipv6": return ipv6(s[...], rfc3986: false)
        case "uuid": return uuid(s)
        case "json-pointer": return jsonPointer(s[...])
        case "json-pointer-uri-fragment": return jsonPointerURIFragment(s)
        case "relative-json-pointer": return relativeJSONPointer(s)
        default: return nil
        }
    }

    // MARK: - Code units

    typealias Units = ArraySlice<UInt16>

    static func isDigit(_ u: UInt16) -> Bool { (0x30...0x39).contains(u) }
    static func isAlpha(_ u: UInt16) -> Bool { (0x41...0x5A).contains(u) || (0x61...0x7A).contains(u) }
    static func isAlnum(_ u: UInt16) -> Bool { isDigit(u) || isAlpha(u) }
    static func isHex(_ u: UInt16) -> Bool {
        isDigit(u) || (0x41...0x46).contains(u) || (0x61...0x66).contains(u)
    }
    static func unit(_ c: Character) -> UInt16 { c.utf16.first! }
    static func digits(_ s: Units) -> Bool { !s.isEmpty && s.allSatisfy(isDigit) }
    static func number(_ s: Units) -> Int { s.reduce(0) { $0 * 10 + Int($1 - 0x30) } }

    /// JavaScript `\s`: WhiteSpace and LineTerminator (code units or points).
    static func isJSSpace(_ u: UInt32) -> Bool {
        switch u {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    /// JavaScript `.` without the `s` flag.
    static func isJSLineTerminator(_ u: UInt16) -> Bool { u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029 }

    /// `%` and two hex digits at `i`.
    static func percent(_ s: Units, _ i: Int) -> Bool {
        s[i] == 0x25 && i + 2 < s.endIndex && isHex(s[i + 1]) && isHex(s[i + 2])
    }

    // MARK: - Dates and times

    /// Line 4.
    static let days = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    /// Lines 3 and 93-115: `^(\d\d\d\d)-(\d\d)-(\d\d)$`, a real day (leap years, line 88).
    static func date(_ s: Units) -> Bool {
        guard s.count == 10 else { return false }
        let a = s.startIndex
        guard digits(s[a..<a + 4]), s[a + 4] == 0x2D, digits(s[a + 5..<a + 7]), s[a + 7] == 0x2D,
              digits(s[a + 8..<a + 10]) else { return false }
        let year = number(s[a..<a + 4]), month = number(s[a + 5..<a + 7]), day = number(s[a + 8..<a + 10])
        guard (1...12).contains(month), day >= 1 else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return day <= (month == 2 && leap ? 29 : days[month])
    }

    /// Lines 5 and 117-154: `^(\d\d):(\d\d):(\d\d)(\.\d+)?(z|([+-])(\d\d):(\d\d))?$/i`;
    /// `full` (`time` and `date-time`) needs the zone; a leap second only at 23:59 UTC.
    static func time(full: Bool, _ s: Units) -> Bool {
        var i = s.startIndex
        func two() -> Int? {
            guard i + 2 <= s.endIndex, digits(s[i..<i + 2]) else { return nil }
            defer { i += 2 }
            return number(s[i..<i + 2])
        }
        func colon() -> Bool {
            guard i < s.endIndex, s[i] == 0x3A else { return false }
            i += 1
            return true
        }
        guard let hour = two(), colon(), let minute = two(), colon(), let second = two() else { return false }
        if i < s.endIndex, s[i] == 0x2E {
            i += 1
            let start = i
            while i < s.endIndex, isDigit(s[i]) { i += 1 }
            guard i > start else { return false }
        }
        var zone = false, sign = 0, offsetHour = 0, offsetMinute = 0
        if i < s.endIndex {
            if s[i] == 0x7A || s[i] == 0x5A {
                zone = true
                i += 1
            } else if s[i] == 0x2B || s[i] == 0x2D {
                sign = s[i] == 0x2B ? 1 : -1
                i += 1
                guard let h = two(), colon(), let m = two() else { return false }
                zone = true
                offsetHour = h
                offsetMinute = m
            }
        }
        guard i == s.endIndex else { return false }
        if hour > 23 || minute > 59 || second > 60 || offsetHour > 23 || offsetMinute > 59 || (full && !zone) {
            return false
        }
        if second < 60 { return true }
        let utcMinute = (hour * 60 + minute - sign * (offsetHour * 60 + offsetMinute) + 24 * 60) % (24 * 60)
        return utcMinute == 23 * 60 + 59
    }

    /// Lines 156-167: split on `/t|\s/i`; exactly two parts, a date and a full time.
    static func dateTime(_ s: [UInt16]) -> Bool {
        let parts = s.split(omittingEmptySubsequences: false) {
            $0 == 0x74 || $0 == 0x54 || isJSSpace(UInt32($0))
        }
        return parts.count == 2 && date(parts[0]) && time(full: true, parts[1])
    }

    /// Lines 58-62: RFC 3339 Appendix A duration (no `i` flag).
    static func duration(_ s: [UInt16]) -> Bool {
        guard s.first == unit("P") else { return false }
        var i = 1
        func designators(_ allowed: [String]) -> Bool? {
            // Digits-and-designator pairs up to `T` or the end, as one of `allowed`.
            var letters = ""
            while i < s.count, s[i] != unit("T") {
                let start = i
                while i < s.count, isDigit(s[i]) { i += 1 }
                guard i > start, i < s.count else { return nil }
                letters.append(Character(UnicodeScalar(UInt8(truncatingIfNeeded: s[i]))))
                guard s[i] < 0x80 else { return nil }
                i += 1
            }
            if letters.isEmpty { return false }
            return allowed.contains(letters) ? true : nil
        }
        // `\d+W` alone.
        if s.count >= 3, s.last == unit("W"), s[1..<s.count - 1].allSatisfy(isDigit) { return true }
        guard let date = designators(["Y", "YM", "YMD", "M", "MD", "D"]) else { return false }
        if i == s.count { return date }
        i += 1  // `T`
        guard i < s.count, let time = designators(["H", "HM", "HMS", "M", "MS", "S"]) else { return false }
        return time && i == s.count
    }

    // MARK: - Identifiers

    /// Line 17: `^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i`.
    static func uuid(_ s: [UInt16]) -> Bool {
        guard s.count == 36 else { return false }
        for (i, u) in s.enumerated() {
            if [8, 13, 18, 23].contains(i) ? u != 0x2D : !isHex(u) { return false }
        }
        return true
    }

    /// Lines 52-53 (`leadingZeros`: `(?:25[0-5]|2[0-4]\d|[01]?\d\d?)`, also the
    /// URI expressions' IPv4) and line 56's octet (`25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d`).
    static func ipv4(_ s: Units, leadingZeros: Bool) -> Bool {
        let parts = s.split(separator: 0x2E, omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { octet($0, leadingZeros: leadingZeros) }
    }

    static func octet(_ s: Units, leadingZeros: Bool) -> Bool {
        guard (1...3).contains(s.count), digits(s), number(s) <= 255 else { return false }
        return leadingZeros || s.count == 1 || s.first != 0x30
    }

    /// Lines 6-7: `^(?=.{1,253}$)` then labels of 1-63 letters, digits and
    /// inner hyphens, joined by dots (`i`).
    static func hostname(_ s: Units) -> Bool {
        guard (1...253).contains(s.count) else { return false }
        return s.split(separator: 0x2E, omittingEmptySubsequences: false).allSatisfy { label in
            guard (1...63).contains(label.count), isAlnum(label.first!), isAlnum(label.last!) else { return false }
            return label.allSatisfy { isAlnum($0) || $0 == 0x2D }
        }
    }

    // MARK: - JSON pointers

    /// Line 18: `^(?:\/(?:[^~/]|~0|~1)*)*$`.
    static func jsonPointer(_ s: Units) -> Bool {
        guard let first = s.first else { return true }
        guard first == 0x2F else { return false }
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == 0x7E {
                guard i + 1 < s.endIndex, s[i + 1] == 0x30 || s[i + 1] == 0x31 else { return false }
                i += 1
            }
            i += 1
        }
        return true
    }

    /// Lines 19-20: `^#(?:\/(?:[a-z0-9_\-.!$&'()*+,;:=@]|%[0-9a-f]{2}|~0|~1)*)*$/i`.
    static func jsonPointerURIFragment(_ s: [UInt16]) -> Bool {
        guard s.first == 0x23 else { return false }
        let body = s[1...]
        guard body.isEmpty || body.first == 0x2F else { return false }
        let allowed = Set("_-.!$&'()*+,;:=@/".utf16)
        var i = body.startIndex
        while i < body.endIndex {
            let u = body[i]
            if u == 0x7E {
                guard i + 1 < body.endIndex, body[i + 1] == 0x30 || body[i + 1] == 0x31 else { return false }
                i += 2
            } else if u == 0x25 {
                guard percent(body, i) else { return false }
                i += 3
            } else {
                guard isAlnum(u) || allowed.contains(u) else { return false }
                i += 1
            }
        }
        return true
    }

    /// Lines 21-22: `^(?:0|[1-9][0-9]*)(?:#|(?:\/(?:[^~/]|~0|~1)*)*)$`.
    static func relativeJSONPointer(_ s: [UInt16]) -> Bool {
        var i = 0
        while i < s.count, isDigit(s[i]) { i += 1 }
        guard i > 0, i == 1 || s[0] != 0x30 else { return false }
        let rest = s[i...]
        return rest.count == 1 && rest.first == 0x23 || jsonPointer(rest)
    }
}

extension CfworkerFormat {
    // MARK: - IPv6

    /// Line 56 (`rfc3986` false: an embedded IPv4 octet without leading
    /// zeros) and the IPv6address inside the URI expressions' `[...]`
    /// (lines 9 and 171, `rfc3986`: octets as `[01]?\d\d?`). Both spell
    /// RFC 4291 text: 1-4 hex digit groups; without `::` exactly eight (an
    /// IPv4 tail counts two); with one `::` at most seven; the IPv4 tail only
    /// last (`i`).
    static func ipv6(_ s: Units, rfc3986: Bool) -> Bool {
        guard !s.isEmpty else { return false }
        var compressed: Int?  // group count before `::`
        var groups = 0
        var i = s.startIndex
        if s.starts(with: [0x3A, 0x3A]) {
            compressed = 0
            i += 2
            if i == s.endIndex { return true }
        }
        while i < s.endIndex {
            var j = i
            while j < s.endIndex, s[j] != 0x3A { j += 1 }
            let piece = s[i..<j]
            if j == s.endIndex, piece.contains(0x2E) {
                // The IPv4 tail: two groups.
                guard ipv4(piece, leadingZeros: rfc3986) else { return false }
                groups += 2
            } else {
                guard (1...4).contains(piece.count), piece.allSatisfy(isHex) else { return false }
                groups += 1
            }
            if j == s.endIndex { break }
            // `:` then a group, or `::` then a group or the end.
            if j + 1 < s.endIndex, s[j + 1] == 0x3A {
                guard compressed == nil else { return false }
                compressed = groups
                i = j + 2
                if i == s.endIndex { break }
            } else {
                i = j + 1
                guard i < s.endIndex else { return false }
            }
        }
        return compressed == nil ? groups == 8 : groups <= 7
    }

    // MARK: - Email

    /// Lines 24-49: a quoted or dot-atom local part, `@`, then a host that is
    /// an `[IPv4]`, `[IPv6:...]` or a hostname; local part at most 64 and host
    /// at most 253 code units; an unquoted local part has no leading,
    /// trailing or doubled dot.
    static func email(_ s: [UInt16]) -> Bool {
        let atomSpecials = Set("!#$%&'*+/=?^_`{|}~-.".utf16)
        var i = 0
        if s.first == 0x22 {
            i = 1
            var closed = false
            while i < s.count {
                let u = s[i]
                if u == 0x22 { closed = true; i += 1; break }
                if u == 0x5C {
                    guard i + 1 < s.count, (0x20...0x7E).contains(s[i + 1]) else { return false }
                    i += 2
                    continue
                }
                guard (0x20...0x21).contains(u) || (0x23...0x5B).contains(u) || (0x5D...0x7E).contains(u) else {
                    return false
                }
                i += 1
            }
            guard closed else { return false }
        } else {
            while i < s.count, isAlnum(s[i]) || atomSpecials.contains(s[i]) { i += 1 }
            guard i > 0 else { return false }
        }
        guard i < s.count, s[i] == 0x40 else { return false }
        let name = s[0..<i], host = s[(i + 1)...]
        // `(.+)$`: no line terminator in the host.
        guard !host.isEmpty, !host.contains(where: isJSLineTerminator) else { return false }
        guard name.count <= 64, host.count <= 253 else { return false }
        if name.first != 0x22, name.first == 0x2E || name.last == 0x2E
            || zip(name, name.dropFirst()).contains(where: { $0 == 0x2E && $1 == 0x2E }) {
            return false
        }
        if host.first == 0x5B, host.last == 0x5D, host.count >= 2 {
            let address = host.dropFirst().dropLast()
            let tag = Array("ipv6:".utf16)
            if address.count >= 5, zip(address.prefix(5), tag).allSatisfy({ ($0 | 0x20) == $1 }) {
                return ipv6(address.dropFirst(5), rfc3986: false)
            }
            return ipv4(address, leadingZeros: true)
        }
        return hostname(host)
    }
}

extension CfworkerFormat {
    // MARK: - URI and URI reference

    static let subDelims = Set("-._~!$&'()*+,;=".utf16)

    /// The URI expressions' character classes (`i`). `quote`: the
    /// `uri-reference` expression (line 9) also admits `"` in a host, path,
    /// query and fragment (Ajv's), never in user information.
    struct URIClasses {
        let quote: Bool
        func host(_ u: UInt16) -> Bool { isAlnum(u) || subDelims.contains(u) || (quote && u == 0x22) }
        func user(_ u: UInt16) -> Bool { isAlnum(u) || subDelims.contains(u) || u == 0x3A }
        func pchar(_ u: UInt16) -> Bool { host(u) || u == 0x3A || u == 0x40 }
        func query(_ u: UInt16) -> Bool { pchar(u) || u == 0x2F || u == 0x3F }
    }

    /// `uri`, lines 169-176: `NOT_URI_FRAGMENT` (a `/` or `:`) and `URI_PATTERN`:
    /// a scheme, then a hierarchical part that is not empty.
    static func uri(_ s: [UInt16]) -> Bool {
        guard s.contains(0x2F) || s.contains(0x3A), let colon = scheme(s) else { return false }
        return reference(s[(colon + 1)...], hierarchical: true, URIClasses(quote: false))
    }

    /// `uri-reference`, lines 8-9: an optional scheme, then an optional
    /// hierarchical part, query and fragment.
    static func uriReference(_ s: [UInt16]) -> Bool {
        let classes = URIClasses(quote: true)
        if let colon = scheme(s), reference(s[(colon + 1)...], hierarchical: false, classes) { return true }
        return reference(s[...], hierarchical: false, classes)
    }

    /// `[a-z][a-z0-9+\-.]*:`: the index of its `:`.
    static func scheme(_ s: [UInt16]) -> Int? {
        guard let colon = s.firstIndex(of: 0x3A), colon > 0, isAlpha(s[0]) else { return nil }
        let extra = Set("+-.".utf16)
        return s[1..<colon].allSatisfy { isAlnum($0) || extra.contains($0) } ? colon : nil
    }

    /// `(?://authority path-abempty | /path | segment-nz path)` (`hierarchical`:
    /// not empty), then `(?:\?query)?(?:#fragment)?$`.
    static func reference(_ s: Units, hierarchical: Bool, _ c: URIClasses) -> Bool {
        var i = s.startIndex
        /// A run of `allowed` units or `%XX`, up to a `stop` unit or the end.
        func run(_ allowed: (UInt16) -> Bool, stop: Set<UInt16>) -> Bool {
            while i < s.endIndex, !stop.contains(s[i]) {
                if s[i] == 0x25 {
                    guard percent(s, i) else { return false }
                    i += 3
                } else {
                    guard allowed(s[i]) else { return false }
                    i += 1
                }
            }
            return true
        }
        let pathStops: Set<UInt16> = [0x3F, 0x23]
        let pathChar: (UInt16) -> Bool = { c.pchar($0) || $0 == 0x2F }
        if s[i...].starts(with: [0x2F, 0x2F]) {
            i += 2
            var end = i
            while end < s.endIndex, ![0x2F, 0x3F, 0x23].contains(s[end]) { end += 1 }
            let authority = s[i..<end]
            var hostStart = i
            if let at = authority.firstIndex(of: 0x40) {
                guard authority[(at + 1)...].firstIndex(of: 0x40) == nil else { return false }
                var k = i
                while k < at {
                    if s[k] == 0x25 { guard percent(s, k), k + 2 < at else { return false }; k += 3 }
                    else { guard c.user(s[k]) else { return false }; k += 1 }
                }
                hostStart = at + 1
            }
            i = hostStart
            if i < end, s[i] == 0x5B {
                guard let close = s[i..<end].firstIndex(of: 0x5D), ipLiteral(s[(i + 1)..<close]) else { return false }
                i = close + 1
            } else {
                while i < end, s[i] != 0x3A {
                    if s[i] == 0x25 { guard percent(s, i), i + 2 < end else { return false }; i += 3 }
                    else { guard c.host(s[i]) else { return false }; i += 1 }
                }
            }
            if i < end {
                guard s[i] == 0x3A, s[(i + 1)..<end].allSatisfy(isDigit) else { return false }
            }
            i = end
            guard run(pathChar, stop: pathStops) else { return false }
        } else {
            let start = i
            guard run(pathChar, stop: pathStops) else { return false }
            if hierarchical, i == start { return false }
        }
        if i < s.endIndex, s[i] == 0x3F {
            i += 1
            guard run(c.query, stop: [0x23]) else { return false }
        }
        if i < s.endIndex, s[i] == 0x23 {
            i += 1
            guard run(c.query, stop: []) else { return false }
        }
        return i == s.endIndex
    }

    /// `\[(?:IPv6address|[Vv][0-9a-f]+\.[a-z0-9\-._~!$&'()*+,;=:]+)\]`'s inside.
    static func ipLiteral(_ s: Units) -> Bool {
        if let first = s.first, first == 0x76 || first == 0x56 {
            let body = s.dropFirst()
            guard let dot = body.firstIndex(of: 0x2E), dot > body.startIndex,
                  body[..<dot].allSatisfy(isHex) else { return false }
            let tail = body[(dot + 1)...]
            return !tail.isEmpty && tail.allSatisfy { isAlnum($0) || subDelims.contains($0) || $0 == 0x3A }
        }
        return ipv6(s, rfc3986: true)
    }

    // MARK: - URI template

    /// Lines 10-12 (RFC 6570): literals (any unit but controls, space, DEL and
    /// `"<>%\^`{|}`), `%XX`, and `{op? varspec(,varspec)*}` (`i`).
    static func uriTemplate(_ s: [UInt16]) -> Bool {
        let forbidden = Set("\"<>%\\^`{|}".utf16)
        let operators = Set("+#./;?&=,!@|".utf16)
        var i = 0
        /// `(?:[a-z0-9_]|%XX)+`.
        func name() -> Bool {
            let start = i
            while i < s.count {
                if s[i] == 0x25 { guard percent(s[...], i) else { return false }; i += 3 }
                else if isAlnum(s[i]) || s[i] == 0x5F { i += 1 }
                else { break }
            }
            return i > start
        }
        /// varname (`.` varname)* then `:[1-9][0-9]{0,3}` or `*`, optional.
        func varspec() -> Bool {
            guard name() else { return false }
            while i < s.count, s[i] == 0x2E {
                i += 1
                guard name() else { return false }
            }
            if i < s.count, s[i] == 0x3A {
                i += 1
                let start = i
                while i < s.count, isDigit(s[i]) { i += 1 }
                guard (1...4).contains(i - start), s[start] != 0x30 else { return false }
            } else if i < s.count, s[i] == 0x2A {
                i += 1
            }
            return true
        }
        while i < s.count {
            let u = s[i]
            if u == 0x7B {
                i += 1
                if i < s.count, operators.contains(s[i]) { i += 1 }
                guard varspec() else { return false }
                while i < s.count, s[i] == 0x2C {
                    i += 1
                    guard varspec() else { return false }
                }
                guard i < s.count, s[i] == 0x7D else { return false }
                i += 1
            } else if u == 0x25 {
                guard percent(s[...], i) else { return false }
                i += 3
            } else {
                guard u > 0x20, u != 0x7F, !forbidden.contains(u) else { return false }
                i += 1
            }
        }
        return true
    }
}

extension CfworkerFormat {
    // MARK: - URL

    /// Lines 13-16 (dperini's expression, flags `iu`: code points), without its
    /// backtracking: `(?:https?|ftp)://`, optional `\S+@` user information, a
    /// public IPv4 or a domain with an alphabetic top-level label,
    /// `(?::\d{2,5})?`, `(?:/[^\s]*)?`. `\S+@` may hold any `@` before the
    /// host, so each split is tried.
    static func url(_ s: [Unicode.Scalar]) -> Bool {
        // `i` with `u` folds U+017F to `s`.
        func letter(_ c: Unicode.Scalar, _ ascii: Character) -> Bool {
            let lower = Character(String(c).lowercased())
            return lower == ascii || (ascii == "s" && c.value == 0x17F)
        }
        func literal(_ text: String, at start: Int) -> Bool {
            let chars = Array(text)
            guard start + chars.count <= s.count else { return false }
            return chars.indices.allSatisfy { i in
                chars[i].isLetter ? s[start + i].isASCII && letter(s[start + i], chars[i])
                    || s[start + i].value == 0x17F && chars[i] == "s" : String(s[start + i]) == String(chars[i])
            }
        }
        var rest: Int
        if literal("http", at: 0) {
            rest = 4
            if rest < s.count, letter(s[rest], "s") { rest += 1 }
        } else if literal("ftp", at: 0) {
            rest = 3
        } else {
            return false
        }
        guard literal("://", at: rest) else { return false }
        rest += 3
        func space(_ c: Unicode.Scalar) -> Bool { isJSSpace(c.value) }
        if hostPortPath(s, from: rest) { return true }
        var i = rest
        while i < s.count {
            if space(s[i]) { return false }  // `\S+` ends; no later `@` can follow it
            if s[i] == "@", i > rest, hostPortPath(s, from: i + 1) { return true }
            i += 1
        }
        return false
    }

    static func hostChar(_ c: Unicode.Scalar, digits: Bool) -> Bool {
        (c.isASCII && (isAlpha(UInt16(c.value)) || digits && isDigit(UInt16(c.value))))
            || (0xA1...0xFFFF).contains(c.value)
    }

    /// From `start`: the host (the longest run of host characters), then
    /// `(?::\d{2,5})?(?:/[^\s]*)?$`.
    static func hostPortPath(_ s: [Unicode.Scalar], from start: Int) -> Bool {
        var i = start
        while i < s.count, hostChar(s[i], digits: true) || s[i] == "." || s[i] == "-" { i += 1 }
        guard i > start, publicIPv4(s[start..<i]) || domain(s[start..<i]) else { return false }
        if i < s.count, s[i] == ":" {
            let portStart = i + 1
            i = portStart
            while i < s.count, s[i].isASCII, isDigit(UInt16(s[i].value)) { i += 1 }
            guard (2...5).contains(i - portStart) else { return false }
        }
        guard i < s.count else { return true }
        guard s[i] == "/" else { return false }
        return !s[(i + 1)...].contains { isJSSpace($0.value) }
    }

    /// The IPv4 branch: first octet 1-223, two middle `1?\d{1,2}|2[0-4]\d|25[0-5]`,
    /// last 1-254, and not 10/8, 127/8, 169.254/16, 192.168/16 or 172.16/12
    /// (its lookaheads).
    static func publicIPv4(_ s: ArraySlice<Unicode.Scalar>) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map { String(String.UnicodeScalarView($0)) }
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let first = Int(parts[0]), let second = Int(parts[1]), let third = Int(parts[2]), let last = Int(parts[3])
        else { return false }
        func noLeadingZero(_ p: String) -> Bool { p.count == 1 || p.first != "0" }
        guard noLeadingZero(parts[0]), (1...223).contains(first),
              noLeadingZero(parts[3]), (1...254).contains(last) else { return false }
        for (text, value) in [(parts[1], second), (parts[2], third)] {
            // `1?\d{1,2}` takes any one or two digits and 100-199; three digits need no leading zero.
            guard text.count < 3 || (text.first != "0" && value <= 255) else { return false }
        }
        switch parts[0] {
        case "10", "127": return false
        case "169": return parts[1] != "254"
        case "192": return parts[1] != "168"
        case "172": return !["16", "17", "18", "19", "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "30", "31"]
            .contains(parts[1])
        default: return true
        }
    }

    /// `label(\.label)*\.tld`: labels of host characters and single inner
    /// hyphens; the top-level label two or more letters (or U+00A1-U+FFFF).
    static func domain(_ s: ArraySlice<Unicode.Scalar>) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let tld = parts.last, tld.count >= 2,
              tld.allSatisfy({ hostChar($0, digits: false) }) else { return false }
        return parts.dropLast().allSatisfy { label in
            guard let first = label.first, let last = label.last, first != "-", last != "-" else { return false }
            return label.allSatisfy { hostChar($0, digits: true) || $0 == "-" }
                && !zip(label, label.dropFirst()).contains { $0 == "-" && $1 == "-" }
        }
    }
}
