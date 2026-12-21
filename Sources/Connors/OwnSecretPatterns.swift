import Foundation

/// Rules we maintain ourselves, for secrets that GitLeaks doesn't cover or
/// only catches behind a loose context-dependent rule. Like the generated
/// rules, these are exact regular expressions with optional keyword filters
/// and entropy floors; see `RedactionCategory.forRuleID` for their UI group.
enum OwnSecretPatterns {
    static let sources: [SecretPatternSource] = [
        // Stripe and Svix/Standard Webhooks signing secrets. Stripe documents
        // the `whsec_` prefix without a fixed body length; the CLI scrubber
        // accepts base64 bodies (`[a-zA-Z0-9+/]+=*`), so accept a broad
        // base64 body and let entropy reject placeholders like `whsec_000…`.
        SecretPatternSource(
            id: "webhook-signing-secret",
            label: "webhook signing secret",
            regex: "\\b(whsec_[A-Za-z0-9+/]{32,128}={0,2})(?![A-Za-z0-9+/=])",
            caseInsensitive: false,
            keywords: ["whsec_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "webhook-discord-url",
            label: "discord webhook url",
            regex: "\\b(https?://(?:(?:ptb|canary)\\.)?discord(?:app)?\\.com/api(?:/v[0-9]{1,2})?/webhooks/[0-9]{17,20}/[A-Za-z0-9_-]{60,100})(?![A-Za-z0-9_-])",
            caseInsensitive: false,
            keywords: ["discord.com/api/", "discordapp.com/api/"],
            minEntropy: nil),
        SecretPatternSource(
            id: "cloudflare-api-token",
            label: "cloudflare api token",
            regex: "\\b(cf(?:k|ut|at|ast)_[A-Za-z0-9]{40}[0-9a-f]{8})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["cfk_", "cfut_", "cfat_", "cfast_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "supabase-personal-access-token",
            label: "supabase personal access token",
            regex: "\\b(sbp_(?:oauth_|v0_)?[a-f0-9]{40})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["sbp_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "supabase-secret-key",
            label: "supabase secret key",
            regex: "\\b(sb_secret_[A-Za-z0-9_-]{22}_[A-Za-z0-9_-]{8})(?![A-Za-z0-9_-])",
            caseInsensitive: false,
            keywords: ["sb_secret_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "docker-hub-pat",
            label: "docker hub personal access token",
            regex: "\\b(dckr_pat_[A-Za-z0-9_-]{27})(?![A-Za-z0-9_-])",
            caseInsensitive: false,
            keywords: ["dckr_pat_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "vercel-access-token",
            label: "vercel access token",
            regex: "\\b(vcp_[A-Za-z0-9]{56})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["vcp_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "groq-api-key",
            label: "groq api key",
            regex: "\\b(gsk_[A-Za-z0-9]{52})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["gsk_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "xai-api-key",
            label: "xai api key",
            regex: "\\b(xai-[A-Za-z0-9]{80})(?![A-Za-z0-9_-])",
            caseInsensitive: false,
            keywords: ["xai-"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "netlify-prefixed-token",
            label: "netlify access token",
            regex: "\\b(nf[pocub]_[A-Za-z0-9_]{36})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["nfp_", "nfc_", "nfo_", "nfu_", "nfb_"],
            minEntropy: Double(3.0)),
        SecretPatternSource(
            id: "doppler-service-token",
            label: "doppler service token",
            regex: "\\b(dp\\.st\\.(?:[a-z0-9_-]{2,35}\\.)?[A-Za-z0-9]{40,44})(?![A-Za-z0-9_])",
            caseInsensitive: false,
            keywords: ["dp.st."],
            minEntropy: Double(3.0)),
    ]
}
