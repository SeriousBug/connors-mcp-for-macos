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

@Test func shannonEntropyMatchesKnownValues() {
    #expect(SecretScanner.shannonEntropy(of: "") == 0)
    #expect(SecretScanner.shannonEntropy(of: "aaaa") == 0)
    #expect(SecretScanner.shannonEntropy(of: "ab") == 1.0)
    #expect(SecretScanner.shannonEntropy(of: "aaaabbbb") == 1.0)
    #expect(SecretScanner.shannonEntropy(of: "abcdefghijklmnop") == 4.0)
}
