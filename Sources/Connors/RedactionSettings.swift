import Foundation

/// User-facing groups of default secret rules. Each category can be toggled
/// off in the Redaction tab; the same switch applies to accessibility trees
/// and screenshot OCR.
enum RedactionCategory: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case paymentCards
    case ssn
    case apiKeys
    case webhookSecrets
    case jwt
    case privateKeys

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paymentCards: return "Credit Card Numbers"
        case .ssn: return "US Social Security Numbers"
        case .apiKeys: return "API Keys & Tokens"
        case .webhookSecrets: return "Webhook Signing Secrets"
        case .jwt: return "JSON Web Tokens"
        case .privateKeys: return "Private Keys"
        }
    }

    var detail: String {
        switch self {
        case .paymentCards:
            return "Visa, Mastercard, American Express, Discover, and JCB numbers verified by brand prefix and Luhn checksum."
        case .ssn:
            return "Social Security numbers in 3-2-4 form, excluding ranges the SSA never issues."
        case .apiKeys:
            return "Cloud, SaaS, package-registry, and developer-service API keys and access tokens."
        case .webhookSecrets:
            return "Webhook signing secrets such as Stripe's whsec_ keys and Slack/Teams webhook URLs."
        case .jwt:
            return "eyJ-style JSON Web Tokens and base64-encoded JWT headers."
        case .privateKeys:
            return "PEM private key blocks and age secret keys."
        }
    }

    var icon: String {
        switch self {
        case .paymentCards: return "creditcard"
        case .ssn: return "person.text.rectangle"
        case .apiKeys: return "key"
        case .webhookSecrets: return "link.badge.plus"
        case .jwt: return "doc.badge.gearshape"
        case .privateKeys: return "lock.doc"
        }
    }

    /// Maps a rule id from GitLeaks or our own rule set to its UI category.
    static func forRuleID(_ id: String) -> RedactionCategory {
        switch id {
        case "private-key", "age-secret-key":
            return .privateKeys
        case "jwt", "jwt-base64":
            return .jwt
        case "microsoft-teams-webhook", "slack-webhook-url":
            return .webhookSecrets
        default:
            // Own webhook/secret rules use the `webhook-` prefix.
            if id.hasPrefix("webhook-") { return .webhookSecrets }
            return .apiKeys
        }
    }
}

struct CustomRedactionRule: @unchecked Sendable {
    let label: String
    let regex: NSRegularExpression
}

struct RedactionConfiguration: @unchecked Sendable {
    var disabledCategories: Set<RedactionCategory> = []
    var customRules: [CustomRedactionRule] = []

    /// Compiles the Redaction tab's custom-rule text: one regex per line,
    /// blank lines and `#` comments ignored. Invalid lines are reported and
    /// skipped; valid lines still apply.
    static func compileCustomRules(_ text: String) -> (
        rules: [CustomRedactionRule], error: String?
    ) {
        var rules: [CustomRedactionRule] = []
        var errors: [String] = []
        for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            do {
                let regex = try NSRegularExpression(pattern: line, options: [.anchorsMatchLines])
                rules.append(CustomRedactionRule(label: "custom rule", regex: regex))
            } catch {
                errors.append("Line \(index + 1): invalid regular expression — \(error.localizedDescription)")
            }
        }
        return (rules, errors.isEmpty ? nil : errors.joined(separator: "\n"))
    }
}

/// Thread-safe holder for the active redaction configuration. SecretScanner
/// reads a snapshot on each scan; the app updates it when Redaction settings
/// change.
final class RedactionRulesStore: @unchecked Sendable {
    static let shared = RedactionRulesStore()

    private let lock = NSLock()
    private var configuration = RedactionConfiguration()

    func snapshot() -> RedactionConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return configuration
    }

    @discardableResult
    func apply(
        disabledCategories: Set<RedactionCategory>, customRulesText: String
    ) -> (error: String?, customRuleCount: Int) {
        let compiled = RedactionConfiguration.compileCustomRules(customRulesText)
        let newConfiguration = RedactionConfiguration(
            disabledCategories: disabledCategories, customRules: compiled.rules)
        lock.lock()
        configuration = newConfiguration
        lock.unlock()
        return (compiled.error, compiled.rules.count)
    }
}
