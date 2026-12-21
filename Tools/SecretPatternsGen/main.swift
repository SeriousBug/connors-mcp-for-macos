// SecretPatternsGen transforms the vendored GitLeaks rule configuration
// (vendor/secrets/gitleaks.toml, MIT — see vendor/secrets/README.md) into
// Sources/Connors/SecretPatternsGenerated.swift. Run it with:
//
//     swift run SecretPatternsGen
//
// Conversions it performs:
//   - Go/RE2 `(?i)`/`(?-i)` inline flags -> a caseInsensitive flag on the entry.
//   - Python/Go `(?P<name>` named groups -> plain non-capturing groups (ICU
//     dislikes some of the names, and the scanner never reads captures).
//   - Go-only constructs ICU rejects (bare `}}` template braces, scoped (?s:)
//     flags) are rewritten.
//   - Keyword lists lowercased for the scanner's pre-filter.
//   - Every regex is compiled with NSRegularExpression before emission; a regex the
//     runtime engine cannot run is dropped and reported, never silently shipped.
//
// Credit card and US SSN detection is not here; it lives in Sources/Connors/
// SecretScanner.swift, format-validated natively (Luhn checksum; SSA never-issued
// ranges). See vendor/secrets/README.md for why TruffleHog (AGPL), the CC-BY-SA
// secrets-patterns-db datasets, Nuclei, and Earlybird's rule files are not used.

import Foundation
import TOMLKit

private struct Pattern {
    let id: String
    let label: String
    let regex: String
    let caseInsensitive: Bool
    let keywords: [String]
    let minEntropy: Double?
}

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // Tools/SecretPatternsGen
    .deletingLastPathComponent()  // Tools
    .deletingLastPathComponent()  // repository root

private let sourceURL = repoRoot.appendingPathComponent("vendor/secrets/gitleaks.toml")
private let outputURL = repoRoot.appendingPathComponent("Sources/Connors/SecretPatternsGenerated.swift")

/// Upstream rules we deliberately leave out. `generic-api-key` matches any
/// `key: value` / `token=value` pair with enough entropy, which redacts
/// placeholders like `api_key: REPLACE_ME_WITH_YOUR_KEY` and ordinary
/// configuration text; users can add a scoped custom regex in the Redaction
/// tab if they want that behavior back.
private let excludedIDs: Set<String> = ["generic-api-key"]

/// Makes a Go/RE2 pattern runnable by ICU/NSRegularExpression.
private func normalize(_ regex: String) -> (regex: String, caseInsensitive: Bool) {
    let caseInsensitive = regex.contains("(?i)")
    var result = regex.replacingOccurrences(of: "(?i)", with: "")
    result = result.replacingOccurrences(of: "(?-i)", with: "")
    // Python-style scoped flags like `(?s:.)`: keep the group, drop the flag. In
    // accessibility text every value is flattened to one line, so `.` already
    // covers what those scoped flags were matching.
    result = result.replacingOccurrences(of: "(?s:", with: "(?:")
    result = result.replacingOccurrences(of: "(?m:", with: "(?:")
    // The scanner never reads capture groups, so named groups become plain ones.
    // (ICU rejects underscored names like `key_ops`, which Go allows, and Go
    // `(?P<name>` is not ICU syntax at all. RE2 has no lookbehind, so `(?<` in
    // gitleaks always introduces a named group.)
    let namedGroup = try! NSRegularExpression(pattern: "\\(\\?P?<[^>]+>")
    result = namedGroup.stringByReplacingMatches(
        in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "(?:")
    return (escapeLoneBraces(result), caseInsensitive)
}

/// Go treats a `}` that closes no `{n,m}` quantifier as a literal (gitleaks uses
/// `{{template}}` placeholders); ICU rejects it outright. Escape exactly those
/// lone braces, leaving quantifiers, escape sequences, and bare `{` untouched.
private func escapeLoneBraces(_ pattern: String) -> String {
    let chars = Array(pattern)
    var result: [Character] = []
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if c == "\\" {
            result.append(c)
            if i + 1 < chars.count {
                result.append(chars[i + 1])
                i += 2
            } else {
                i += 1
            }
            continue
        }
        if c == "{" {
            // Consume the whole group if it is a well-formed {n}, {n,} or {n,m}
            // quantifier; otherwise the `{` is a literal, which ICU accepts.
            var j = i + 1
            var digits = 0
            while j < chars.count && chars[j].isNumber { j += 1; digits += 1 }
            if digits > 0 {
                if j < chars.count && chars[j] == "," {
                    j += 1
                    while j < chars.count && chars[j].isNumber { j += 1 }
                    if j < chars.count && chars[j] == "}" {
                        // {n,m} or {n,}
                        result.append(contentsOf: chars[i...j])
                        i = j + 1
                        continue
                    }
                } else if j < chars.count && chars[j] == "}" {
                    result.append(contentsOf: chars[i...j])
                    i = j + 1
                    continue
                }
            }
            result.append(c)
            i += 1
            continue
        }
        if c == "}" {
            result.append("\\")
            result.append("}")
            i += 1
            continue
        }
        result.append(c)
        i += 1
    }
    return String(result)
}

private func label(for id: String) -> String {
    id.replacingOccurrences(of: "-", with: " ")
}

/// A Swift string literal for the generated file.
private func swiftLiteral(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar {
        case "\\": result += "\\\\"
        case "\"": result += "\\\""
        case "\n": result += "\\n"
        case "\r": result += "\\r"
        case "\t": result += "\\t"
        default: result.unicodeScalars.append(scalar)
        }
    }
    result.unicodeScalars.append("\"")
    return result
}

func main() throws {
    let toml = try String(contentsOf: sourceURL, encoding: .utf8)
    // Decoding by table traversal: gitleaks rule tables are heterogeneous, and
    // TOMLKit's Codable support trips on the optional keys that differ per rule.
    let config = try TOMLTable(string: toml)
    guard let rules = config["rules"]?.array else {
        fatalError("no `rules` array in \(sourceURL.path)")
    }

    var patterns: [Pattern] = []
    var seen = Set<String>()
    var skipped: [String] = []
    var notes: [String] = []

    for ruleValue in rules {
        guard let rule = ruleValue.table else {
            skipped.append("(a rules entry that is not a table)")
            continue
        }
        guard let id = rule["id"]?.string else {
            skipped.append("(a rule without an id)")
            continue
        }
        if rule["unreferenced"]?.bool == true {
            skipped.append("\(id) (unreferenced)")
            continue
        }
        if excludedIDs.contains(id) {
            skipped.append("\(id) (disabled: too many false positives)")
            continue
        }
        guard let rawRegex = rule["regex"]?.string else {
            skipped.append("\(id) (path-only rule)")
            continue
        }
        let (regex, caseInsensitive) = normalize(rawRegex)
        var options: NSRegularExpression.Options = []
        if caseInsensitive { options.insert(.caseInsensitive) }
        var compileFailure = ""
        if (try? NSRegularExpression(pattern: regex, options: options)) == nil {
            do {
                _ = try NSRegularExpression(pattern: regex, options: options)
            } catch {
                compileFailure = ": \(error.localizedDescription)"
            }
            skipped.append("\(id) (regex does not compile as ICU\(compileFailure))")
            continue
        }
        guard seen.insert(regex).inserted else {
            skipped.append("\(id) (duplicate of an earlier rule)")
            continue
        }
        // GitLeaks guards looser rules with a Shannon-entropy minimum over the
        // secret (capture group 1 when the regex has one). Carried through so the
        // scanner applies the same guard.
        let entropyValue = rule["minEntropy"] ?? rule["entropy"]
        let minEntropy = entropyValue?.double ?? entropyValue?.int.map(Double.init)
        if entropyValue != nil && minEntropy == nil {
            notes.append("\(id): entropy guard has an unparsable value and is dropped")
        }
        if rule["keywordsAreRegex"] != nil {
            notes.append("\(id): keywordsAreRegex treated as plain keywords")
        }
        let keywords = rule["keywords"]?.array?.compactMap { $0.string } ?? []
        patterns.append(Pattern(
            id: id,
            label: label(for: id),
            regex: regex,
            caseInsensitive: caseInsensitive,
            keywords: keywords.map { $0.lowercased() },
            minEntropy: minEntropy
        ))
    }

    var output = """
        // Generated by SecretPatternsGen (swift run SecretPatternsGen). Do not edit by hand;
        // edit vendor/secrets/gitleaks.toml and regenerate. See vendor/secrets/README.md.
        //
        // Patterns derived from GitLeaks' rule configuration, MIT License,
        // https://github.com/gitleaks/gitleaks. TruffleHog (AGPL) rules are deliberately excluded.

        import Foundation

        /// One GitLeaks rule, normalized so ICU regex engines can run it.
        struct SecretPatternSource {
            let id: String
            /// Short human label, from the rule id: `aws-access-token` -> `aws access token`.
            let label: String
            let regex: String
            let caseInsensitive: Bool
            /// Lowercased keywords; the regex is only tried when the text contains one.
            let keywords: [String]
            /// Shannon-entropy floor for the secret (capture group 1 when the regex has one).
            let minEntropy: Double?
        }

        enum SecretPatterns {
            static let sources: [SecretPatternSource] = [

        """
    for pattern in patterns {
        let keywords = pattern.keywords.map(swiftLiteral).joined(separator: ", ")
        let minEntropy = pattern.minEntropy.map { "Double(\($0))" } ?? "nil"
        output += "        SecretPatternSource(id: \(swiftLiteral(pattern.id)), label: \(swiftLiteral(pattern.label)), "
            + "regex: \(swiftLiteral(pattern.regex)), caseInsensitive: \(pattern.caseInsensitive), "
            + "keywords: [\(keywords)], minEntropy: \(minEntropy)),\n"
    }
    output += "    ]\n}\n"

    try output.write(to: outputURL, atomically: true, encoding: .utf8)

    print("wrote \(outputURL.path): \(patterns.count) patterns from \(rules.count) rules")
    if !skipped.isEmpty {
        print("skipped: \(skipped.count)")
        for note in skipped { print("  \(note)") }
    }
    if !notes.isEmpty {
        print("notes: \(notes.count)")
        for note in notes { print("  \(note)") }
    }
}

try main()
