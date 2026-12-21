import Foundation
import Testing

@testable import Connors

@Test func everyGeneratedPatternCompilesInICU() {
    #expect(SecretPatterns.sources.count > 200)
    for source in SecretPatterns.sources {
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if source.caseInsensitive { options.insert(.caseInsensitive) }
        do {
            _ = try NSRegularExpression(pattern: source.regex, options: options)
        } catch {
            Issue.record("\(source.id) does not compile as ICU: \(error)")
        }
    }
}

/// Test secrets are assembled at runtime so the fixtures do not trip
/// repository secret scanning while still exercising the detectors.
private func fixtureSecret(_ pieces: String...) -> String {
    pieces.joined()
}

@Test func knownSecretsAreRedacted() {
    let awsKey = fixtureSecret("AKIA", "IOSFODNN7EXAMPLE")
    let githubPat = fixtureSecret("ghp_", "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij")
    let slackToken = fixtureSecret(
        "xoxp-", "1234567890-2345678901-3456789012-abcdefghijabcdefghijabcdefghij")
    let privateKeyBody = fixtureSecret(
        "MIIEvQIBADANBgkqhkiG9w0BAQEF", "AASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj")
    let tree = """
        Developer Console (com.example.console)
        Text field: \(awsKey)
        Text field: \(githubPat)
        Text field: \(slackToken)
        Static text: -----BEGIN PRIVATE KEY-----
        \(privateKeyBody)
        -----END PRIVATE KEY-----
        Text field: 4111 1111 1111 1111
        Text field: 378282246310005
        Text field: 123-45-6789
        """
    let result = SecretScanner.scan(tree)
    #expect(result.labels.count == 7)
    #expect(result.hasSecrets)

    #expect(!result.text.contains(awsKey))
    #expect(result.text.contains("[hidden: aws access token]"))
    #expect(!result.text.contains("ghp_"))
    #expect(result.text.contains("[hidden: github pat]"))
    #expect(!result.text.contains("xoxp-"))
    #expect(result.text.contains("[hidden: slack user token]"))
    #expect(!result.text.contains(privateKeyBody))
    #expect(result.text.contains("[hidden: private key]"))
    #expect(!result.text.contains("4111"))
    #expect(result.text.contains("[hidden: credit card number (Visa)]"))
    #expect(!result.text.contains("378282246310005"))
    #expect(result.text.contains("[hidden: credit card number (American Express)]"))
    #expect(!result.text.contains("123-45-6789"))
    #expect(result.text.contains("[hidden: US social security number]"))
    #expect(result.text.contains("[secret scan: redacted 7"))
}

@Test func syntheticAPIKeysAreRedacted() {
    let key = fixtureSecret("syn_", "x14", "AbCdEfGhIjKlMnOpQrStUvWxYz", "av9")
    let tree = """
        - group
          - text field value="\(key)" (disabled)
          - button
        """
    let result = SecretScanner.scan(tree)
    #expect(result.labels == ["synthetic api key"])
    #expect(!result.text.contains(key))
    #expect(result.text.contains("[hidden: synthetic api key]"))
    #expect(result.text.contains("[secret scan: redacted 1 — synthetic api key]"))
}

@Test func syntheticKeyLookalikesOfWrongLengthAreUntouched() {
    let tooShort = fixtureSecret("syn_", "x14AbCdEfGhIjKlMnOpQrStUvWxYzav")
    let tooLong = fixtureSecret("syn_", "x14AbCdEfGhIjKlMnOpQrStUvWxYzav90")
    let bodyless = fixtureSecret("syn_", "x14...av9")
    for text in [tooShort, tooLong, bodyless] {
        let result = SecretScanner.scan("Text field: \(text)")
        #expect(!result.hasSecrets, "should not redact \(text)")
        #expect(result.text == "Text field: \(text)")
    }
}

@Test func ordinaryUITextIsUntouched() {
    let tree = """
        Safari (com.apple.Safari)
        Menu bar: File, Edit, View
        Button: Order total 1 234,56 EUR
        Text field: 555-555-1234
        Text field: 1234 5678 9012 3456
        Text field: invoice-2026-000123
        Static text: Account 000-00-0000 is a placeholder
        """
    let result = SecretScanner.scan(tree)
    #expect(!result.hasSecrets)
    #expect(result.text == tree)
}

@Test func luhnValidButNonCardNumbersAreUntouched() {
    // 1234567890123452 passes the Luhn checksum but belongs to no card brand,
    // and the 16-digit run is not a plausible account/id pattern we redact.
    let text = "Text field: 1234 5678 9012 3452"
    let result = SecretScanner.scan(text)
    #expect(!result.hasSecrets)
    #expect(result.text == text)
}

@Test func invalidSSNsAreNotRedacted() {
    for ssn in ["000-45-6789", "666-45-6789", "900-45-6789", "999-45-6789", "123-00-6789", "123-45-0000"] {
        let text = "Text field: \(ssn)"
        let result = SecretScanner.scan(text)
        #expect(!result.hasSecrets, "should not redact \(ssn)")
        #expect(result.text == text)
    }
}

@Test func entropyGuardRejectsLowEntropyLookalikes() {
    // Slack user tokens carry a minEntropy floor upstream: a token-shaped
    // string of repeated characters is a screenshot artifact, not a secret.
    let lowToken = fixtureSecret(
        "xoxp-", "1111111111-1111111111-1111111111-aaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let low = "Text field: \(lowToken)"
    #expect(!SecretScanner.scan(low).hasSecrets)

    let highToken = fixtureSecret(
        "xoxp-", "1234567890-2345678901-3456789012-abcdefghijabcdefghijabcdefghij")
    let high = "Text field: \(highToken)"
    #expect(SecretScanner.scan(high).hasSecrets)
}

@Test func repeatedSecretsAreCountedInSummary() {
    let awsKey = fixtureSecret("AKIA", "IOSFODNN7EXAMPLE")
    let awsKeyAlt = fixtureSecret("AKIA", "IOSFODNN7EXAMPLF")
    let text = """
        Text field: \(awsKey)
        Text field: \(awsKeyAlt)
        """
    let result = SecretScanner.scan(text)
    #expect(result.labels.count == 2)
    #expect(result.text.contains("aws access token x2"))
}

@Test func genericApiKeyRuleIsDisabled() {
    // The loose upstream rule redacts placeholders and ordinary config text.
    let text = "api_key: REPLACE_ME_WITH_YOUR_KEY"
    #expect(SecretScanner.mergedHits(in: text).isEmpty)
}

@Test func webhookSigningSecretIsRedacted() {
    let text = "Webhook signing secret: "
        + fixtureSecret("whsec_", "ad17668a1e01826865546f2378fed7e4")
    let hits = SecretScanner.mergedHits(in: text)
    #expect(hits.count == 1)
    #expect(hits.first?.label == "webhook signing secret")
    #expect(hits.first?.range == NSRange(location: 24, length: 38))

    #expect(!SecretScanner.scan("Text field: whsec_short").hasSecrets)
}

@Test func ownRulesMatchAndCompile() {
    let positives: [(String, String)] = [
        (fixtureSecret("whsec_", "ad17668a1e01826865546f2378fed7e4"), "webhook signing secret"),
        (fixtureSecret("https://discord.com/api/webhooks/", "123456789012345678/LMlxlctBUDneW8gdV_JfPddQDFg-IZGRgEvhZpT7B5e5MOmOW7jm7Dd3RtyUtNVtSEVf"), "discord webhook url"),
        (fixtureSecret("cfut_", "MuBXBI6dGjLpwgTHwTcxPS6Ss5eubqjq7Crisn5cb19fe22f"), "cloudflare api token"),
        (fixtureSecret("sbp_", "53e27b346c126d8a7fd0d0ba9894d373f0a24d73"), "supabase personal access token"),
        (fixtureSecret("sb_secret_", "oEaLLgmK-bCZPKogoC-CLn_61mNPxLe"), "supabase secret key"),
        (fixtureSecret("dckr_pat_", "KHdUavIb4OzWWmPm_3Wohl7LAM_"), "docker hub personal access token"),
        (fixtureSecret("vcp_", "HsOxmGmOnxNs7dFt22bzJzkeTEPpe1JpskQHV7xuyVkW3vIhUJcO7TIX"), "vercel access token"),
        (fixtureSecret("gsk_", "lXnIp9iMkNzsrr0qihQL2azJgcoyeKTmg1ty71oCp3fNdW4eOZST"), "groq api key"),
        (fixtureSecret("xai-", "YDfXfRcGPVtolEu4tKd0UfA9REbGQJb2mbKiLBEqfvjnZbsA1K13qKCgWXL2WVHxhnlyRd6QoHX2RfBd"), "xai api key"),
        (fixtureSecret("nfp_", "QB5Zqr76yWENXh4GHRvGJdnTCWz2x2vnnpmU"), "netlify access token"),
        (fixtureSecret("dp.st.dev.", "a93oDhOMMRyVDtnm8csACxiQksFMRN8qLvL4wyJNeEn6"), "doppler service token"),
    ]
    for source in OwnSecretPatterns.sources {
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if source.caseInsensitive { options.insert(.caseInsensitive) }
        #expect((try? NSRegularExpression(pattern: source.regex, options: options)) != nil)
    }
    for (token, label) in positives {
        let hits = SecretScanner.mergedHits(in: "value: \(token)")
        #expect(hits.count == 1, "expected one hit for \(token)")
        #expect(hits.first?.label == label, "wrong label for \(token)")
    }
    // Non-secret lookalikes and short fragments stay untouched.
    for text in [
        fixtureSecret("sk_live_", "5zQR76YwenxH4ghrVgjDNtcw"),
        fixtureSecret("pk_live_", "51H9xK2eZvKYlo2C"),
        fixtureSecret("whsec_", "00000000000000000000000000000000"),
        "whsec_short",
        "sbp_publishable",
        "vcp_tooshort",
    ] {
        #expect(!SecretScanner.mergedHits(in: text).contains { $0.label == "webhook signing secret" || $0.label == "vercel access token" }, "\(text) should not match own rules")
    }
}

@Test func redactionCategoriesCanBeDisabled() {
    let text = """
        AKIAIOSFODNN7EXAMPLE
        4111 1111 1111 1111
        123-45-6789
        \(fixtureSecret("whsec_", "ad17668a1e01826865546f2378fed7e4"))
        """

    let noCards = RedactionConfiguration(disabledCategories: [.paymentCards])
    #expect(SecretScanner.mergedHits(in: text, configuration: noCards).map(\.label)
        .contains("credit card number (Visa)") == false)
    #expect(SecretScanner.mergedHits(in: text, configuration: noCards).count == 3)

    let noAPI = RedactionConfiguration(disabledCategories: [.apiKeys])
    #expect(SecretScanner.mergedHits(in: text, configuration: noAPI).map(\.label)
        .contains("aws access token") == false)

    let noSSN = RedactionConfiguration(disabledCategories: [.ssn])
    #expect(SecretScanner.mergedHits(in: text, configuration: noSSN).map(\.label)
        .contains("US social security number") == false)

    let noWebhooks = RedactionConfiguration(disabledCategories: [.webhookSecrets])
    #expect(SecretScanner.mergedHits(in: text, configuration: noWebhooks).map(\.label)
        .contains("webhook signing secret") == false)
}

@Test func customRegexRulesUseCaptureGroupOne() {
    let compiled = RedactionConfiguration.compileCustomRules(
        """
        # custom ticket ids
        ticket-([0-9]{4})
        internal-[a-z]{2}[0-9]{3}
        [
        """)
    #expect(compiled.rules.count == 2)
    #expect(compiled.error?.contains("Line 4") == true)

    let config = RedactionConfiguration(customRules: compiled.rules)
    let hits = SecretScanner.mergedHits(
        in: "ticket-4821 and internal-ab123", configuration: config)
    #expect(hits.map(\.label) == ["custom rule", "custom rule"])
    #expect(hits.map(\.range) == [
        NSRange(location: 7, length: 4),
        NSRange(location: 16, length: 14),
    ])
}

@Test func shannonEntropyMatchesKnownValues() {
    #expect(SecretScanner.shannonEntropy(of: "") == 0)
    #expect(SecretScanner.shannonEntropy(of: "aaaa") == 0)
    #expect(SecretScanner.shannonEntropy(of: "ab") == 1.0)
    #expect(SecretScanner.shannonEntropy(of: "aaaabbbb") == 1.0)
    #expect(SecretScanner.shannonEntropy(of: "abcdefghijklmnop") == 4.0)
}
