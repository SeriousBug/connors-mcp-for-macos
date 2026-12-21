import Foundation

/// What a scan of tree text produced: the text with secrets masked, and one
/// label per redaction so the caller can tell the user something was hidden.
struct SecretScanResult: Sendable {
    let text: String
    let labels: [String]

    var hasSecrets: Bool { !labels.isEmpty }
}

/// Redacts well-known secrets (API keys, tokens, private keys, payment card
/// numbers, US social security numbers) from text before an agent sees it.
///
/// The regex rules come from GitLeaks' rule set, vendored and transformed at
/// build time (see `Tools/SecretPatternsGen` and `vendor/secrets/README.md`).
/// Card and SSN detection is implemented natively here: a candidate digit
/// string is only redacted when it passes the format validators (Luhn
/// checksum and card-brand prefix/length; SSA never-issued number ranges),
/// so ordinary UI numbers are left alone.
enum SecretScanner {
    private struct Compiled {
        let label: String
        let category: RedactionCategory
        let regex: NSRegularExpression
        let keywords: [String]
        let minEntropy: Double?
    }

    struct Hit {
        let range: NSRange
        let label: String
    }

    private static let compiled: [Compiled] =
        (SecretPatterns.sources + OwnSecretPatterns.sources).compactMap { source in
            var options: NSRegularExpression.Options = [.anchorsMatchLines]
            if source.caseInsensitive { options.insert(.caseInsensitive) }
            guard let regex = try? NSRegularExpression(pattern: source.regex, options: options) else {
                return nil  // SecretPatternsGen validates these; belt and braces.
            }
            return Compiled(
                label: source.label,
                category: .forRuleID(source.id),
                regex: regex,
                keywords: source.keywords,
                minEntropy: source.minEntropy)
        }

    // A run of 13-19 digits, optionally grouped with spaces or dashes, not
    // embedded in a longer digit run. Only a candidate; the brand and Luhn
    // checks decide whether it is a card number.
    private static let cardCandidate = try! NSRegularExpression(
        pattern: "(?<![0-9-])([0-9][0-9 -]{11,17}[0-9])(?![0-9-])")

    private static let ssnCandidate = try! NSRegularExpression(
        pattern: "(?<![0-9])([0-9]{3})-([0-9]{2})-([0-9]{4})(?![0-9])")

    // Synthetic.new API keys: `syn_` plus 32 URL-safe characters (36 total).
    private static let syntheticKeyCandidate = try! NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_-])syn_[A-Za-z0-9_-]{32}(?![A-Za-z0-9_-])")

    static func scan(_ text: String) -> SecretScanResult {
        let merged = mergedHits(in: text)
        guard !merged.isEmpty else { return SecretScanResult(text: text, labels: []) }
        let masked = mask(hits: merged, in: text as NSString)
        return SecretScanResult(text: masked.text, labels: masked.labels)
    }

    /// The raw secret hits in `text` — merged, ordered, with their character
    /// ranges — for callers that need positions instead of masked text
    /// (see `ScreenshotRedactor`).
    static func mergedHits(in text: String) -> [Hit] {
        mergedHits(in: text, configuration: RedactionRulesStore.shared.snapshot())
    }

    static func mergedHits(in text: String, configuration: RedactionConfiguration) -> [Hit] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var hits: [Hit] = []

        // GitLeaks + own rules, with the upstream keyword pre-filter so most
        // rules are skipped without touching the regex engine.
        let lowercased = text.lowercased()
        for pattern in compiled {
            if configuration.disabledCategories.contains(pattern.category) { continue }
            if !pattern.keywords.isEmpty, !pattern.keywords.contains(where: lowercased.contains) {
                continue
            }
            for match in pattern.regex.matches(in: text, options: [], range: fullRange) {
                // GitLeaks semantics: the secret is capture group 1 when the
                // rule has one (the match may carry keyword context around
                // it), the whole match otherwise. Entropy is scored on the
                // secret; redaction covers only the secret.
                var secretRange = match.range
                if match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound {
                    secretRange = match.range(at: 1)
                }
                if let minEntropy = pattern.minEntropy {
                    guard shannonEntropy(of: ns.substring(with: secretRange)) >= minEntropy else { continue }
                }
                hits.append(Hit(range: secretRange, label: pattern.label))
            }
        }

        // User-defined regex rules from the Redaction tab. Capture group 1 is
        // the secret when present; otherwise the whole match is covered.
        for rule in configuration.customRules {
            for match in rule.regex.matches(in: text, options: [], range: fullRange) {
                var secretRange = match.range
                if match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound {
                    secretRange = match.range(at: 1)
                }
                guard secretRange.location != NSNotFound, secretRange.length > 0 else { continue }
                hits.append(Hit(range: secretRange, label: rule.label))
            }
        }

        if !configuration.disabledCategories.contains(.paymentCards) {
            scanCards(in: ns, hits: &hits)
        }
        if !configuration.disabledCategories.contains(.ssn) {
            scanSSNs(in: ns, hits: &hits)
        }
        if !configuration.disabledCategories.contains(.apiKeys) {
            scanSyntheticKeys(in: ns, hits: &hits)
        }
        guard !hits.isEmpty else { return [] }

        // Merge overlapping matches (rules can hit the same text).
        let sorted = hits.sorted {
            $0.range.location != $1.range.location
                ? $0.range.location < $1.range.location
                : $0.range.length > $1.range.length
        }
        var merged: [Hit] = []
        for hit in sorted {
            if var last = merged.last, NSMaxRange(last.range) > hit.range.location {
                if NSMaxRange(hit.range) > NSMaxRange(last.range) {
                    last = hit
                    merged[merged.count - 1] = last
                }
                continue
            }
            merged.append(hit)
        }
        return merged
    }

    private static func scanCards(in ns: NSString, hits: inout [Hit]) {
        for match in cardCandidate.matches(in: ns as String, options: [], range: NSRange(location: 0, length: ns.length)) {
            let candidate = ns.substring(with: match.range(at: 1))
            let digits = candidate.filter { $0 != " " && $0 != "-" }
            guard let brand = cardBrand(for: digits) else { continue }
            hits.append(Hit(range: match.range(at: 1), label: "credit card number (\(brand))"))
        }
    }

    private static func scanSSNs(in ns: NSString, hits: inout [Hit]) {
        for match in ssnCandidate.matches(in: ns as String, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard let area = Int(ns.substring(with: match.range(at: 1))),
                  let group = Int(ns.substring(with: match.range(at: 2))),
                  let serial = Int(ns.substring(with: match.range(at: 3))),
                  isValidSSN(area: area, group: group, serial: serial) else { continue }
            hits.append(Hit(range: match.range, label: "US social security number"))
        }
    }

    private static func scanSyntheticKeys(in ns: NSString, hits: inout [Hit]) {
        for match in syntheticKeyCandidate.matches(
            in: ns as String, options: [], range: NSRange(location: 0, length: ns.length))
        {
            hits.append(Hit(range: match.range, label: "synthetic api key"))
        }
    }

    /// Replace each merged hit span with a `[hidden: label]` placeholder.
    /// Summary line at the end.
    private static func mask(hits merged: [Hit], in ns: NSString) -> (text: String, labels: [String]) {
        let mutable = NSMutableString(string: ns as String)
        for hit in merged.reversed() {
            mutable.replaceCharacters(in: hit.range, with: "[hidden: \(hit.label)]")
        }

        var counts: [String: Int] = [:]
        var order: [String] = []
        for hit in merged {
            if counts[hit.label] == nil { order.append(hit.label) }
            counts[hit.label, default: 0] += 1
        }
        let summary = order.map { label in
            counts[label]! > 1 ? "\(label) x\(counts[label]!)" : label
        }.joined(separator: ", ")
        mutable.append("\n[secret scan: redacted \(merged.count) — \(summary)]")
        return (mutable as String, merged.map(\.label))
    }

    // MARK: - Card format validation

    /// The brands this scanner recognizes, with the prefix and length rules each
    /// brand's numbers actually follow. nil for anything that is not a card number.
    private static func cardBrand(for digits: String) -> String? {
        let n = digits.count
        guard (13...19).contains(n), passesLuhn(digits) else { return nil }
        func prefix(_ length: Int) -> Int { Int(digits.prefix(length))! }
        switch digits.first {
        case "4":
            return [13, 16, 19].contains(n) ? "Visa" : nil
        case "5":
            return n == 16 && (51...55).contains(prefix(2)) ? "Mastercard" : nil
        case "3":
            if n == 15, [34, 37].contains(prefix(2)) { return "American Express" }
            if n == 16, (3528...3589).contains(prefix(4)) { return "JCB" }
            return nil
        case "6":
            if n == 16,
                prefix(4) == 6011 || prefix(2) == 65 || (644...649).contains(prefix(3))
                    || (622126...622926).contains(prefix(6))
            { return "Discover" }
            return nil
        default:
            return nil
        }
    }

    private static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        for (offsetFromRight, character) in digits.reversed().enumerated() {
            var value = Int(character.asciiValue! - 48)  // candidate regex guarantees ASCII digits
            if offsetFromRight % 2 == 1 {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
        }
        return sum % 10 == 0
    }

    // MARK: - SSN format validation

    /// Ranges the SSA never issues (POMS RM 10201.035 and the SSN randomization
    /// FAQ): area 000, 666, or 900-999; group 00; serial 0000. Everything else
    /// in the 3-2-4 shape is treated as a possible real number.
    private static func isValidSSN(area: Int, group: Int, serial: Int) -> Bool {
        if area == 0 || area == 666 || area >= 900 { return false }
        if group == 0 || serial == 0 { return false }
        return true
    }

    // MARK: - Entropy guard

    /// Shannon entropy in bits per byte, matching GitLeaks' scoring so the
    /// upstream `minEntropy` floors behave the same here.
    static func shannonEntropy(of text: String) -> Double {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return 0 }
        var counts: [UInt8: Int] = [:]
        for byte in bytes { counts[byte, default: 0] += 1 }
        let total = Double(bytes.count)
        var entropy = 0.0
        for count in counts.values {
            let p = Double(count) / total
            entropy -= p * log2(p)
        }
        return entropy
    }
}
