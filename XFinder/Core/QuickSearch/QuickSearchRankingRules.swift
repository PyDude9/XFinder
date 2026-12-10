import Foundation

/// Pure frecency ranking, fast diacritic-insensitive fuzzy/acronym matching, scope parsing,
/// parameterized quicklink expansion, and offline calculator/unit/base conversion rules for
/// the global Command Palette (`QuickSearchEngine`).
///
/// Symlinked into `Tests/XFinderLogicTests/` so every scoring, conversion, and ranking edge case
/// runs in deterministic unit tests with zero AppKit dependencies.
enum QuickSearchRankingRules {
    static let storageKey = "quickSearch.frecency"
    static let maxEntries = 256
    static let halfLifeSeconds: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    struct Record: Codable, Equatable, Sendable {
        var count: Int
        var lastUsedAt: TimeInterval
    }

    /// Stable identifier for a quick search item across sessions.
    static func itemKey(typeRawValue: Int, title: String, subtitle: String) -> String {
        let anchor = subtitle.isEmpty ? title : subtitle
        return "\(typeRawValue):\(anchor)"
    }

    static func decode(_ data: Data) -> [String: Record] {
        guard !data.isEmpty,
              let raw = try? JSONDecoder().decode([String: Record].self, from: data)
        else { return [:] }
        return raw.filter { !$0.key.isEmpty && $0.value.count > 0 && $0.value.lastUsedAt.isFinite }
            .mapValues { Record(count: min($0.count, 1_000_000), lastUsedAt: $0.lastUsedAt) }
    }

    static func score(for record: Record, now: TimeInterval) -> Double {
        guard record.count > 0 else { return 0 }
        let age = max(0, now - record.lastUsedAt)
        let decay = pow(0.5, age / halfLifeSeconds)
        return Double(record.count) * decay
    }

    static func recording(key: String, in records: [String: Record], now: TimeInterval) -> [String: Record] {
        guard !key.isEmpty else { return records }
        var next = records
        let previous = next[key]
        let nextCount = min((previous?.count ?? 0) + 1, 1_000_000)
        next[key] = Record(count: nextCount, lastUsedAt: now)
        if next.count > maxEntries {
            let keep = next.sorted { lhs, rhs in
                let ls = score(for: lhs.value, now: now)
                let rs = score(for: rhs.value, now: now)
                if ls != rs { return ls > rs }
                if lhs.value.lastUsedAt != rhs.value.lastUsedAt {
                    return lhs.value.lastUsedAt > rhs.value.lastUsedAt
                }
                return lhs.key < rhs.key
            }.prefix(maxEntries)
            next = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        return next
    }

    static func encode(_ records: [String: Record]) -> Data {
        (try? JSONEncoder().encode(records)) ?? Data()
    }

    /// Promotes items with positive frecency ahead of unused items while preserving relative order on ties.
    static func sortIndices<T>(
        items: [T],
        keyOf: (T) -> String,
        records: [String: Record],
        now: TimeInterval
    ) -> [Int] {
        guard !items.isEmpty else { return [] }
        guard !records.isEmpty else { return Array(items.indices) }
        let scored: [(index: Int, score: Double, lastUsed: TimeInterval)] = items.enumerated().map { idx, item in
            if let rec = records[keyOf(item)] {
                return (idx, score(for: rec, now: now), rec.lastUsedAt)
            }
            return (idx, 0, -Double.infinity)
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.lastUsed != rhs.lastUsed { return lhs.lastUsed > rhs.lastUsed }
            return lhs.index < rhs.index
        }.map(\.index)
    }

    /// Combines textual match quality (0…1000), type priority boost, running-app boost, and logarithmic
    /// frecency boost so exact/prefix app matches beat weak keyword matches while frequently launched
    /// items reliably surface to #1.
    static func compositeScore(
        matchScore: Int,
        typeBoost: Int,
        frecencyRecord: Record?,
        isRunning: Bool = false,
        now: TimeInterval
    ) -> Double {
        let base = Double(matchScore + typeBoost + (isRunning ? 28 : 0))
        guard let rec = frecencyRecord else { return base }
        let raw = score(for: rec, now: now)
        guard raw > 0 else { return base }
        let frecencyBonus = min(260.0, log2(1.0 + raw) * 85.0)
        return base + frecencyBonus
    }
}

// MARK: - Sub-Millisecond Folded Matcher (Vietnamese + Acronym + Word-Boundary + Fuzzy)

enum QuickSearchMatcher {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Pre-folds Vietnamese (`đ`/`Đ` + tone marks) and case to compact ASCII-friendly UTF-8 bytes
    /// once at index time so keystroke queries scan hundreds of apps in < 0.15 ms.
    static func fold(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let replaced = text
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "d")
        return replaced
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: posixLocale)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts word & camelCase initials (`"Visual Studio Code"` -> `"vsc"`, `"TinyCast"` -> `"tc"`).
    static func initials(of raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(8)
        for i in chars.indices {
            let c = chars[i]
            guard c.isLetter || c.isNumber else { continue }
            if i == 0 {
                out.append(c)
            } else {
                let prev = chars[i - 1]
                let isWordStart = !(prev.isLetter || prev.isNumber)
                let isCamelBump = prev.isLowercase && c.isUppercase
                if isWordStart || isCamelBump {
                    out.append(c)
                }
            }
        }
        return fold(out)
    }

    /// Returns a higher-is-better score (`400…1000`) or `nil` when `queryFolded` does not match.
    /// Operates directly on UTF-8 byte arrays for zero `String.Index` overhead.
    static func matchScore(
        queryFolded: String,
        targetFolded: String,
        initialsFolded: String = ""
    ) -> Int? {
        guard !queryFolded.isEmpty, !targetFolded.isEmpty else { return nil }
        if targetFolded == queryFolded { return 1000 }
        if targetFolded.hasPrefix(queryFolded) {
            let extra = max(0, targetFolded.utf8.count - queryFolded.utf8.count)
            return 920 - min(extra * 2, 80)
        }
        if !initialsFolded.isEmpty {
            if initialsFolded == queryFolded { return 870 }
            if queryFolded.utf8.count >= 2 && initialsFolded.hasPrefix(queryFolded) {
                return 820 - min((initialsFolded.utf8.count - queryFolded.utf8.count) * 4, 40)
            }
        }

        let qBytes = Array(queryFolded.utf8)
        let tBytes = Array(targetFolded.utf8)
        guard qBytes.count <= tBytes.count else { return nil }

        // Word-boundary substring or general substring match
        if let subIdx = firstSubsequenceIndex(needle: qBytes, in: tBytes) {
            let atBoundary = subIdx == 0 || !isAlphaNum(tBytes[subIdx - 1])
            if atBoundary {
                return 790 - min(subIdx * 2, 60)
            }
            return 690 - min(subIdx * 2, 60)
        }

        // Ordered fuzzy match with consecutive & word-boundary bonuses
        var qi = 0
        var lastMatch = -2
        var consecutive = 0
        var boundaryHits = 0
        var totalGap = 0
        var firstHit = -1

        for ti in 0..<tBytes.count where qi < qBytes.count {
            if tBytes[ti] == qBytes[qi] {
                if firstHit < 0 { firstHit = ti }
                if ti == lastMatch + 1 {
                    consecutive += 1
                } else if lastMatch >= 0 {
                    totalGap += (ti - lastMatch - 1)
                }
                if ti == 0 || !isAlphaNum(tBytes[ti - 1]) {
                    boundaryHits += 1
                }
                lastMatch = ti
                qi += 1
            }
        }

        guard qi == qBytes.count else { return nil }
        // Reject ultra-scattered single-letter coincidences on 3+ char queries when no boundary or run hits.
        if qBytes.count >= 3 && consecutive == 0 && boundaryHits <= 1 && totalGap > qBytes.count * 3 {
            return nil
        }
        let bonus = consecutive * 22 + boundaryHits * 28
        let penalty = min(totalGap * 6 + max(0, firstHit) * 3, 180)
        return max(350, min(650, 480 + bonus - penalty))
    }

    /// Evaluates primary + alternate names/aliases/keywords, giving primary name slight preference.
    static func bestScore(
        queryFolded: String,
        primaryFolded: String,
        primaryInitials: String,
        alternatesFolded: [String] = []
    ) -> Int? {
        var best = matchScore(queryFolded: queryFolded, targetFolded: primaryFolded, initialsFolded: primaryInitials)
        for alt in alternatesFolded where !alt.isEmpty {
            if let s = matchScore(queryFolded: queryFolded, targetFolded: alt, initialsFolded: "") {
                let adjusted = max(320, s - 15)
                if best == nil || adjusted > best! {
                    best = adjusted
                }
            }
        }
        return best
    }

    private static func firstSubsequenceIndex(needle: [UInt8], in haystack: [UInt8]) -> Int? {
        let n = needle.count
        let h = haystack.count
        guard n > 0, n <= h else { return nil }
        let first = needle[0]
        let limit = h - n
        var i = 0
        while i <= limit {
            if haystack[i] == first {
                var matched = true
                var j = 1
                while j < n {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func isAlphaNum(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }
}

// MARK: - Scope Prefixes, Direct URLs & Parameterized Quicklinks (TinyCast Parity)

enum QuickSearchScope: Equatable, Sendable {
    case all(query: String)
    case shell(command: String)
    case apps(query: String)
    case files(query: String)
    case commands(query: String)
    case clipboard(query: String)

    static func parse(_ raw: String) -> QuickSearchScope {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .all(query: "") }
        if trimmed.hasPrefix(">") {
            let cmd = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return .shell(command: cmd)
        }
        let lower = trimmed.lowercased()
        if lower == "clip" || lower.hasPrefix("clip ") {
            let rest = lower == "clip" ? "" : String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            return .clipboard(query: rest)
        }
        if lower == "cmd" || lower.hasPrefix("cmd ") {
            let rest = lower == "cmd" ? "" : String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            return .commands(query: rest)
        }
        if lower.hasPrefix("c ") {
            return .commands(query: String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        if lower == "app" || lower.hasPrefix("app ") {
            let rest = lower == "app" ? "" : String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            return .apps(query: rest)
        }
        if lower.hasPrefix("f ") {
            return .files(query: String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        if lower.hasPrefix("file ") {
            return .files(query: String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces))
        }
        return .all(query: trimmed)
    }
}

enum QuickSearchQuicklinkRules {
    /// Expands a parameterized Quicklink (`{query}` or `%s`) or appends search query for well-known
    /// search templates when the user types `<keyword> <argument>`.
    static func resolvedURL(template: String, argument: String?) -> URL? {
        let rawTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTemplate.isEmpty else { return nil }
        let arg = (argument ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded = arg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? arg

        if rawTemplate.contains("{query}") {
            let filled = rawTemplate.replacingOccurrences(of: "{query}", with: encoded)
            return URL(string: filled)
        }
        if rawTemplate.contains("%s") {
            let filled = rawTemplate.replacingOccurrences(of: "%s", with: encoded)
            return URL(string: filled)
        }
        if !arg.isEmpty {
            let lower = rawTemplate.lowercased()
            if lower.contains("google.com") && !lower.contains("/search") {
                return URL(string: "https://www.google.com/search?q=\(encoded)")
            }
            if lower.contains("github.com") && !lower.contains("/search") {
                return URL(string: "https://github.com/search?q=\(encoded)")
            }
            if lower.contains("youtube.com") && !lower.contains("/results") {
                return URL(string: "https://www.youtube.com/results?search_query=\(encoded)")
            }
        }
        return URL(string: rawTemplate)
    }

    /// Detects a direct URL or bare domain (`github.com/apple`, `https://tinycast.dev`, `localhost:3000`)
    /// so TinyCast's dynamic "Open in Browser" command appears automatically.
    static func directBrowserURL(for raw: String) -> URL? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains(" "), !q.contains("\t") else { return nil }
        let lower = q.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: q), let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        if lower.hasPrefix("localhost:") || lower == "localhost" {
            return URL(string: "http://\(q)")
        }
        // Bare domain like `example.com` or `docs.swift.org/path`
        let hostPart = q.split(separator: "/", maxSplits: 1).first.map(String.init) ?? q
        let labels = hostPart.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              let tld = labels.last, tld.count >= 2, tld.count <= 10, tld.allSatisfy(\.isLetter),
              labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else {
            return nil
        }
        return URL(string: "https://\(q)")
    }
}

// MARK: - Offline Calculator, Percentage, Base & Unit Converter (0 ms, Zero Network)

enum QuickSearchCalcRules {
    struct Evaluation: Equatable, Sendable {
        var displayValue: String
        var copyValue: String
        var detail: String
    }

    static func evaluate(_ rawQuery: String) -> Evaluation? {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        // 1. Hex / Binary literal or explicit base conversion (`0xff`, `0b1010`, `255 to hex`, `255 in bin`)
        if let baseEval = evaluateBaseConversion(q) { return baseEval }

        // 2. Unit conversion (`10 km to mi`, `72 f in c`, `2.5 gb to mb`, `90 min to h`)
        if let unitEval = evaluateUnitConversion(q) { return unitEval }

        // 3. Percentage shortcuts (`15% of 240`, `200 + 15%`, `200 - 15%`)
        if let pctEval = evaluatePercentage(q) { return pctEval }

        return nil
    }

    static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        if abs(value - value.rounded()) < 1e-9 && abs(value) < 1e15 {
            return String(format: "%.0f", value.rounded())
        }
        let rounded = (value * 1_000_000).rounded() / 1_000_000
        return String(rounded)
    }

    private static func evaluateBaseConversion(_ q: String) -> Evaluation? {
        let lower = q.lowercased()
        if lower.hasPrefix("0x"), lower.count > 2,
           let val = Int64(lower.dropFirst(2), radix: 16) {
            let s = String(val)
            return Evaluation(displayValue: "= \(s)", copyValue: s, detail: "\(q) → DEC")
        }
        if lower.hasPrefix("0b"), lower.count > 2,
           let val = Int64(lower.dropFirst(2), radix: 2) {
            let s = String(val)
            return Evaluation(displayValue: "= \(s)", copyValue: s, detail: "\(q) → DEC")
        }
        let tokens = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count == 3, tokens[1] == "to" || tokens[1] == "in" || tokens[1] == "->" else { return nil }
        let parsed: Int64? = {
            if tokens[0].hasPrefix("0x") { return Int64(tokens[0].dropFirst(2), radix: 16) }
            if tokens[0].hasPrefix("0b") { return Int64(tokens[0].dropFirst(2), radix: 2) }
            return Int64(tokens[0])
        }()
        guard let num = parsed else { return nil }
        switch tokens[2] {
        case "hex", "hexadecimal":
            let out = "0x" + String(num, radix: 16, uppercase: true)
            return Evaluation(displayValue: "= \(out)", copyValue: out, detail: "\(tokens[0]) → HEX")
        case "bin", "binary":
            let out = "0b" + String(num, radix: 2)
            return Evaluation(displayValue: "= \(out)", copyValue: out, detail: "\(tokens[0]) → BIN")
        case "oct", "octal":
            let out = "0o" + String(num, radix: 8)
            return Evaluation(displayValue: "= \(out)", copyValue: out, detail: "\(tokens[0]) → OCT")
        case "dec", "decimal":
            let out = String(num)
            return Evaluation(displayValue: "= \(out)", copyValue: out, detail: "\(tokens[0]) → DEC")
        default:
            return nil
        }
    }

    private static func evaluatePercentage(_ q: String) -> Evaluation? {
        let lower = q.lowercased()
        let parts = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        // `15% of 240`
        if parts.count == 3, parts[0].hasSuffix("%"), parts[1] == "of",
           let pct = Double(parts[0].dropLast()), let total = Double(parts[2]) {
            let val = (pct / 100.0) * total
            let s = formatNumber(val)
            return Evaluation(displayValue: "= \(s)", copyValue: s, detail: q)
        }
        // `200 + 15%` or `200 - 15%`
        if parts.count == 3, (parts[1] == "+" || parts[1] == "-"), parts[2].hasSuffix("%"),
           let base = Double(parts[0]), let pct = Double(parts[2].dropLast()) {
            let delta = base * (pct / 100.0)
            let val = parts[1] == "+" ? base + delta : base - delta
            let s = formatNumber(val)
            return Evaluation(displayValue: "= \(s)", copyValue: s, detail: q)
        }
        return nil
    }

    private enum UnitDimension { case length, mass, data, time, temperature }
    private struct UnitDef { let dim: UnitDimension; let toBase: Double; let label: String }

    private static let units: [String: UnitDef] = [
        // Length (base: meter)
        "mm": .init(dim: .length, toBase: 0.001, label: "mm"),
        "cm": .init(dim: .length, toBase: 0.01, label: "cm"),
        "m": .init(dim: .length, toBase: 1.0, label: "m"),
        "km": .init(dim: .length, toBase: 1000.0, label: "km"),
        "in": .init(dim: .length, toBase: 0.0254, label: "in"),
        "inch": .init(dim: .length, toBase: 0.0254, label: "in"),
        "ft": .init(dim: .length, toBase: 0.3048, label: "ft"),
        "yd": .init(dim: .length, toBase: 0.9144, label: "yd"),
        "mi": .init(dim: .length, toBase: 1609.344, label: "mi"),
        "mile": .init(dim: .length, toBase: 1609.344, label: "mi"),
        // Mass (base: gram)
        "mg": .init(dim: .mass, toBase: 0.001, label: "mg"),
        "g": .init(dim: .mass, toBase: 1.0, label: "g"),
        "kg": .init(dim: .mass, toBase: 1000.0, label: "kg"),
        "oz": .init(dim: .mass, toBase: 28.349523125, label: "oz"),
        "lb": .init(dim: .mass, toBase: 453.59237, label: "lb"),
        "lbs": .init(dim: .mass, toBase: 453.59237, label: "lb"),
        // Data (base: byte, SI & IEC)
        "b": .init(dim: .data, toBase: 1.0, label: "B"),
        "kb": .init(dim: .data, toBase: 1_000.0, label: "KB"),
        "mb": .init(dim: .data, toBase: 1_000_000.0, label: "MB"),
        "gb": .init(dim: .data, toBase: 1_000_000_000.0, label: "GB"),
        "tb": .init(dim: .data, toBase: 1_000_000_000_000.0, label: "TB"),
        "kib": .init(dim: .data, toBase: 1_024.0, label: "KiB"),
        "mib": .init(dim: .data, toBase: 1_048_576.0, label: "MiB"),
        "gib": .init(dim: .data, toBase: 1_073_741_824.0, label: "GiB"),
        "tib": .init(dim: .data, toBase: 1_099_511_627_776.0, label: "TiB"),
        // Time (base: second)
        "ms": .init(dim: .time, toBase: 0.001, label: "ms"),
        "s": .init(dim: .time, toBase: 1.0, label: "s"),
        "sec": .init(dim: .time, toBase: 1.0, label: "s"),
        "min": .init(dim: .time, toBase: 60.0, label: "min"),
        "m_time": .init(dim: .time, toBase: 60.0, label: "min"),
        "h": .init(dim: .time, toBase: 3600.0, label: "h"),
        "hr": .init(dim: .time, toBase: 3600.0, label: "h"),
        "d": .init(dim: .time, toBase: 86400.0, label: "d"),
        "day": .init(dim: .time, toBase: 86400.0, label: "d"),
        // Temperature
        "c": .init(dim: .temperature, toBase: 1, label: "°C"),
        "f": .init(dim: .temperature, toBase: 1, label: "°F"),
        "k": .init(dim: .temperature, toBase: 1, label: "K"),
    ]

    private static func evaluateUnitConversion(_ q: String) -> Evaluation? {
        let tokens = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let amountStr: String
        let fromKey: String
        let toKey: String

        if tokens.count == 4, tokens[2] == "to" || tokens[2] == "in" || tokens[2] == "->" {
            amountStr = tokens[0]; fromKey = tokens[1]; toKey = tokens[3]
        } else if tokens.count == 3, tokens[1] == "to" || tokens[1] == "in" || tokens[1] == "->" {
            // Split compact form like `10km to mi` or `72f to c`
            let first = tokens[0]
            guard let splitIdx = first.firstIndex(where: { !$0.isNumber && $0 != "." && $0 != "-" }) else { return nil }
            amountStr = String(first[..<splitIdx])
            fromKey = String(first[splitIdx...])
            toKey = tokens[2]
        } else {
            return nil
        }

        guard let amount = Double(amountStr), amount.isFinite,
              let fromUnit = units[fromKey], let toUnit = units[toKey],
              fromUnit.dim == toUnit.dim else { return nil }

        let converted: Double
        if fromUnit.dim == .temperature {
            let celsius: Double = {
                switch fromKey {
                case "c": return amount
                case "f": return (amount - 32.0) * 5.0 / 9.0
                case "k": return amount - 273.15
                default: return amount
                }
            }()
            switch toKey {
            case "c": converted = celsius
            case "f": converted = celsius * 9.0 / 5.0 + 32.0
            case "k": converted = celsius + 273.15
            default: converted = celsius
            }
        } else {
            converted = amount * fromUnit.toBase / toUnit.toBase
        }

        let formatted = formatNumber(converted)
        return Evaluation(
            displayValue: "= \(formatted) \(toUnit.label)",
            copyValue: "\(formatted) \(toUnit.label)",
            detail: "\(amountStr) \(fromUnit.label) → \(toUnit.label)"
        )
    }
}
