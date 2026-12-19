import CryptoKit
import Foundation
import Security

// MARK: - Models

struct RegisteredClient: Codable, Sendable, Identifiable {
    var id: String { clientID }
    let clientID: String
    var clientSecretHash: String?
    let clientName: String
    let redirectURIs: [String]
    let tokenEndpointAuthMethod: String
    let createdAt: Date
    var lastUsedAt: Date?
}

struct AccessTokenRecord: Codable, Sendable {
    let tokenHash: String
    let clientID: String
    let scopes: [String]
    let resource: String
    let issuedAt: Date
    let expiresAt: Date
}

struct RefreshTokenRecord: Codable, Sendable {
    let tokenHash: String
    let clientID: String
    let scopes: [String]
    let resource: String
    let issuedAt: Date
    let expiresAt: Date
}

struct AuthorizationCodeRecord: Codable, Sendable {
    let codeHash: String
    let clientID: String
    let redirectURI: String
    let codeChallenge: String
    let scopes: [String]
    let resource: String
    let expiresAt: Date
}

struct PendingAuthorization: Sendable, Identifiable {
    let id: String
    let clientID: String
    let clientName: String
    let redirectURI: String
    let scopes: [String]
    let resource: String
    let codeChallenge: String
    let state: String?
    let createdAt: Date
}

struct ConnectedClientInfo: Sendable, Identifiable {
    var id: String { clientID }
    let clientID: String
    let clientName: String
    let createdAt: Date
    let lastUsedAt: Date?
    let activeTokens: Int
    let scopes: [String]
}

struct TokenResponse: Sendable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int
    let refreshToken: String
    let scope: String
}

struct OAuthFailure: Error, Sendable {
    let status: Int
    let code: String
    let description: String
}

private struct PersistedOAuthState: Codable {
    var clients: [RegisteredClient] = []
    var accessTokens: [AccessTokenRecord] = []
    var refreshTokens: [RefreshTokenRecord] = []
}

// MARK: - Store

actor OAuthStore {
    static let supportedScopes = ["mcp"]
    static let accessTokenLifetime: TimeInterval = 60 * 60
    static let refreshTokenLifetime: TimeInterval = 30 * 24 * 60 * 60
    static let authorizationCodeLifetime: TimeInterval = 5 * 60
    static let authorizationRequestLifetime: TimeInterval = 5 * 60

    nonisolated let issuer: String
    nonisolated let resource: String

    private var state = PersistedOAuthState()
    private var codes: [String: AuthorizationCodeRecord] = [:]
    private var pending: [String: PendingAuthorization] = [:]
    private var continuations: [String: CheckedContinuation<Bool, Never>] = [:]
    private let storageURL: URL?
    private var lastPersisted = Date.distantPast
    private var onChange: (@Sendable () -> Void)?

    init(port: Int, storageDirectory: URL? = nil) {
        issuer = "http://127.0.0.1:\(port)"
        resource = "http://127.0.0.1:\(port)/mcp"

        let support =
            storageDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Connors", isDirectory: true)
        let url = support?.appendingPathComponent("oauth.json")
        storageURL = url
        if let url, let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode(PersistedOAuthState.self, from: data)
        {
            let now = Date()
            var cleaned = decoded
            cleaned.accessTokens.removeAll { $0.expiresAt <= now }
            cleaned.refreshTokens.removeAll { $0.expiresAt <= now }
            state = cleaned
        }
    }

    func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        onChange = handler
    }

    // MARK: Discovery documents

    nonisolated var authorizationServerMetadata: [String: Any] {
        [
            "issuer": issuer,
            "authorization_endpoint": "\(issuer)/authorize",
            "token_endpoint": "\(issuer)/token",
            "registration_endpoint": "\(issuer)/register",
            "revocation_endpoint": "\(issuer)/revoke",
            "scopes_supported": Self.supportedScopes,
            "response_types_supported": ["code"],
            "response_modes_supported": ["query"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "token_endpoint_auth_methods_supported": ["none", "client_secret_post", "client_secret_basic"],
            "revocation_endpoint_auth_methods_supported": ["none", "client_secret_post", "client_secret_basic"],
            "code_challenge_methods_supported": ["S256"],
            "authorization_response_iss_parameter_supported": true,
            "client_id_metadata_document_supported": false,
            "service_documentation": "https://github.com/SeriousBug/connors-mcp-for-macos"
        ]
    }

    // MARK: Dynamic client registration

    func registerClient(_ body: [String: Any]) throws -> [String: Any] {
        guard let redirectURIs = body["redirect_uris"] as? [String], !redirectURIs.isEmpty
        else {
            throw OAuthFailure(
                status: 400, code: "invalid_redirect_uri",
                description: "redirect_uris must be a non-empty array of strings.")
        }
        for uri in redirectURIs where !Self.isAllowedRedirectURI(uri) {
            throw OAuthFailure(
                status: 400, code: "invalid_redirect_uri",
                description: "Redirect URI is not allowed: \(uri)")
        }

        let method = (body["token_endpoint_auth_method"] as? String) ?? "none"
        guard ["none", "client_secret_post", "client_secret_basic"].contains(method) else {
            throw OAuthFailure(
                status: 400, code: "invalid_client_metadata",
                description: "Unsupported token_endpoint_auth_method: \(method)")
        }

        if let responseTypes = body["response_types"] as? [String],
            !responseTypes.contains("code")
        {
            throw OAuthFailure(
                status: 400, code: "invalid_client_metadata",
                description: "Only the authorization code response type is supported.")
        }
        if let grantTypes = body["grant_types"] as? [String],
            !grantTypes.contains("authorization_code")
        {
            throw OAuthFailure(
                status: 400, code: "invalid_client_metadata",
                description: "The authorization_code grant type is required.")
        }

        let rawName = (body["client_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (rawName?.isEmpty == false ? rawName! : "MCP Client")
        let clientID = "cns_client_" + Self.randomToken(byteCount: 16)
        var secret: String?
        var secretHash: String?
        if method != "none" {
            let generated = Self.randomToken(byteCount: 32)
            secret = generated
            secretHash = Self.hash(generated)
        }

        var client = RegisteredClient(
            clientID: clientID,
            clientSecretHash: secretHash,
            clientName: String(name.prefix(100)),
            redirectURIs: redirectURIs,
            tokenEndpointAuthMethod: method,
            createdAt: Date(),
            lastUsedAt: nil)
        client.lastUsedAt = nil
        state.clients.append(client)
        persist()

        var response: [String: Any] = [
            "client_id": clientID,
            "client_id_issued_at": Int(Date().timeIntervalSince1970),
            "client_name": client.clientName,
            "redirect_uris": redirectURIs,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": method,
            "scope": Self.supportedScopes.joined(separator: " ")
        ]
        if let secret {
            response["client_secret"] = secret
            response["client_secret_expires_at"] = 0
        }
        return response
    }

    // MARK: Authorization endpoint

    func beginAuthorization(
        parameters: [String: String],
        present: @escaping @Sendable (PendingAuthorization) async -> Void
    ) async throws -> URL {
        let clientID = parameters["client_id"] ?? ""
        guard let client = state.clients.first(where: { $0.clientID == clientID }) else {
            throw OAuthFailure(
                status: 400, code: "invalid_client",
                description: "Unknown client_id. Register this client before authorizing.")
        }
        let redirectURI = parameters["redirect_uri"] ?? ""
        guard client.redirectURIs.contains(redirectURI) else {
            throw OAuthFailure(
                status: 400, code: "invalid_request",
                description: "redirect_uri does not match a URI registered for this client.")
        }
        guard parameters["response_type"] == "code" else {
            throw OAuthFailure(
                status: 400, code: "unsupported_response_type",
                description: "Only response_type=code is supported.")
        }
        guard let challenge = parameters["code_challenge"], !challenge.isEmpty,
            (parameters["code_challenge_method"] ?? "plain") == "S256"
        else {
            throw OAuthFailure(
                status: 400, code: "invalid_request",
                description: "PKCE with code_challenge_method=S256 is required.")
        }

        let requestedScopes = Self.parseScopes(parameters["scope"])
        let scopes = requestedScopes.isEmpty ? Self.supportedScopes : requestedScopes
        guard scopes.allSatisfy({ Self.supportedScopes.contains($0) }) else {
            throw OAuthFailure(
                status: 400, code: "invalid_scope",
                description: "Requested scope is not supported.")
        }

        if let requestedResource = parameters["resource"], !requestedResource.isEmpty,
            !Self.isAcceptableResource(requestedResource, port: port)
        {
            throw OAuthFailure(
                status: 400, code: "invalid_target",
                description: "The requested resource does not identify this MCP server.")
        }

        let request = PendingAuthorization(
            id: UUID().uuidString,
            clientID: client.clientID,
            clientName: client.clientName,
            redirectURI: redirectURI,
            scopes: scopes,
            resource: resource,
            codeChallenge: challenge,
            state: parameters["state"],
            createdAt: Date())

        pending[request.id] = request
        onChange?()

        let waitID = request.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.authorizationRequestLifetime))
            await self?.expirePending(waitID)
        }
        Task { await present(request) }

        let approved = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            continuations[waitID] = continuation
        }
        pending.removeValue(forKey: waitID)

        if approved {
            let code = "cns_code_" + Self.randomToken(byteCount: 32)
            codes[Self.hash(code)] = AuthorizationCodeRecord(
                codeHash: Self.hash(code),
                clientID: client.clientID,
                redirectURI: redirectURI,
                codeChallenge: challenge,
                scopes: scopes,
                resource: resource,
                expiresAt: Date().addingTimeInterval(Self.authorizationCodeLifetime))
            return Self.redirect(
                to: redirectURI,
                items: [
                    ("code", code),
                    ("state", parameters["state"]),
                    ("iss", issuer)
                ])
        } else {
            return Self.redirect(
                to: redirectURI,
                items: [
                    ("error", "access_denied"),
                    ("error_description", "The user denied the connection request."),
                    ("state", parameters["state"]),
                    ("iss", issuer)
                ])
        }
    }

    func resolveAuthorization(id: String, approved: Bool) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        pending.removeValue(forKey: id)
        continuation.resume(returning: approved)
        onChange?()
    }

    /// Denies every authorization request still waiting, for server restart or app shutdown.
    func denyAllPending() {
        let waiters = continuations
        continuations.removeAll()
        pending.removeAll()
        for continuation in waiters.values {
            continuation.resume(returning: false)
        }
        onChange?()
    }

    private func expirePending(_ id: String) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        pending.removeValue(forKey: id)
        continuation.resume(returning: false)
        onChange?()
    }

    func pendingAuthorizations() -> [PendingAuthorization] {
        pending.values.sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: Token endpoint

    func exchangeAuthorizationCode(
        code: String,
        redirectURI: String,
        codeVerifier: String,
        clientID: String,
        clientSecret: String?
    ) throws -> TokenResponse {
        let client = try authenticateClient(clientID: clientID, clientSecret: clientSecret)
        let codeHash = Self.hash(code)
        guard let record = codes.removeValue(forKey: codeHash) else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant",
                description: "The authorization code is invalid, expired, or already used.")
        }
        guard record.expiresAt > Date() else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant", description: "The authorization code has expired.")
        }
        guard record.clientID == client.clientID else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant",
                description: "The authorization code was issued to another client.")
        }
        guard record.redirectURI == redirectURI else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant",
                description: "redirect_uri does not match the authorization request.")
        }
        let derived = Self.base64URL(Data(SHA256.hash(data: Data(codeVerifier.utf8))))
        guard derived == record.codeChallenge else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant", description: "PKCE verification failed.")
        }
        return issueTokens(client: client, scopes: record.scopes, resource: record.resource)
    }

    func refreshToken(
        _ refreshToken: String,
        clientID: String,
        clientSecret: String?
    ) throws -> TokenResponse {
        let client = try authenticateClient(clientID: clientID, clientSecret: clientSecret)
        let tokenHash = Self.hash(refreshToken)
        guard let index = state.refreshTokens.firstIndex(where: { $0.tokenHash == tokenHash }) else {
            throw OAuthFailure(
                status: 400, code: "invalid_grant", description: "Unknown refresh token.")
        }
        let record = state.refreshTokens.remove(at: index)
        guard record.expiresAt > Date() else {
            persist()
            throw OAuthFailure(
                status: 400, code: "invalid_grant", description: "The refresh token has expired.")
        }
        guard record.clientID == client.clientID else {
            state.refreshTokens.insert(record, at: index)
            throw OAuthFailure(
                status: 400, code: "invalid_grant",
                description: "The refresh token was issued to another client.")
        }
        let response = issueTokens(client: client, scopes: record.scopes, resource: record.resource)
        persist()
        return response
    }

    private func issueTokens(
        client: RegisteredClient,
        scopes: [String],
        resource: String
    ) -> TokenResponse {
        let now = Date()
        let access = "cns_at_" + Self.randomToken(byteCount: 32)
        let refresh = "cns_rt_" + Self.randomToken(byteCount: 32)
        state.accessTokens.append(
            AccessTokenRecord(
                tokenHash: Self.hash(access),
                clientID: client.clientID,
                scopes: scopes,
                resource: resource,
                issuedAt: now,
                expiresAt: now.addingTimeInterval(Self.accessTokenLifetime)))
        state.refreshTokens.append(
            RefreshTokenRecord(
                tokenHash: Self.hash(refresh),
                clientID: client.clientID,
                scopes: scopes,
                resource: resource,
                issuedAt: now,
                expiresAt: now.addingTimeInterval(Self.refreshTokenLifetime)))
        touchClient(client.clientID)
        persist()
        onChange?()
        return TokenResponse(
            accessToken: access,
            tokenType: "Bearer",
            expiresIn: Int(Self.accessTokenLifetime),
            refreshToken: refresh,
            scope: scopes.joined(separator: " "))
    }

    private func authenticateClient(clientID: String, clientSecret: String?) throws -> RegisteredClient {
        guard !clientID.isEmpty, let client = state.clients.first(where: { $0.clientID == clientID }) else {
            throw OAuthFailure(status: 401, code: "invalid_client", description: "Unknown client.")
        }
        if client.tokenEndpointAuthMethod != "none" {
            guard let clientSecret, let expected = client.clientSecretHash,
                Self.hash(clientSecret) == expected
            else {
                throw OAuthFailure(
                    status: 401, code: "invalid_client", description: "Client authentication failed.")
            }
        }
        return client
    }

    func revoke(token: String, clientID: String, clientSecret: String?) {
        _ = try? authenticateClient(clientID: clientID, clientSecret: clientSecret)
        let hash = Self.hash(token)
        state.accessTokens.removeAll { $0.tokenHash == hash }
        state.refreshTokens.removeAll { $0.tokenHash == hash }
        persist()
        onChange?()
    }

    // MARK: Token verification

    func validateAccessToken(_ token: String) -> AccessTokenRecord? {
        pruneExpired()
        let hash = Self.hash(token)
        guard let record = state.accessTokens.first(where: { $0.tokenHash == hash }) else {
            return nil
        }
        guard record.expiresAt > Date(), record.resource == resource else { return nil }
        touchClient(record.clientID)
        return record
    }

    func clientInfo(for token: String) -> (clientID: String, name: String)? {
        guard let record = validateAccessToken(token) else { return nil }
        let name = state.clients.first(where: { $0.clientID == record.clientID })?.clientName ?? "MCP Client"
        return (record.clientID, name)
    }

    // MARK: Management

    func connectedClients() -> [ConnectedClientInfo] {
        pruneExpired()
        let grouped = Dictionary(grouping: state.accessTokens, by: \.clientID)
        return state.clients.compactMap { client in
            let tokens = grouped[client.clientID] ?? []
            guard !tokens.isEmpty else { return nil }
            let scopes = Array(Set(tokens.flatMap(\.scopes))).sorted()
            return ConnectedClientInfo(
                clientID: client.clientID,
                clientName: client.clientName,
                createdAt: client.createdAt,
                lastUsedAt: client.lastUsedAt,
                activeTokens: tokens.count,
                scopes: scopes)
        }
        .sorted { ($0.lastUsedAt ?? $0.createdAt) > ($1.lastUsedAt ?? $1.createdAt) }
    }

    func revokeClient(_ clientID: String) {
        state.accessTokens.removeAll { $0.clientID == clientID }
        state.refreshTokens.removeAll { $0.clientID == clientID }
        persist()
        onChange?()
    }

    func revokeAllClients() {
        state.accessTokens.removeAll()
        state.refreshTokens.removeAll()
        persist()
        onChange?()
    }

    func authorizedClientName(for authorizationHeader: String?) -> (clientID: String, name: String)? {
        guard let authorizationHeader else { return nil }
        let parts = authorizationHeader.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return clientInfo(for: String(parts[1]))
    }

    // MARK: Persistence

    private func touchClient(_ clientID: String) {
        guard let index = state.clients.firstIndex(where: { $0.clientID == clientID }) else { return }
        state.clients[index].lastUsedAt = Date()
        if Date().timeIntervalSince(lastPersisted) > 30 {
            persist()
        }
    }

    private func pruneExpired() {
        let now = Date()
        let oldCount = state.accessTokens.count + state.refreshTokens.count
        state.accessTokens.removeAll { $0.expiresAt <= now }
        state.refreshTokens.removeAll { $0.expiresAt <= now }
        codes = codes.filter { $0.value.expiresAt > now }
        if state.accessTokens.count + state.refreshTokens.count != oldCount {
            persist()
        }
    }

    private func persist() {
        lastPersisted = Date()
        guard let storageURL else { return }
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(state)
            try data.write(to: storageURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            NSLog("Connors: failed to persist OAuth state: \(error)")
        }
    }

    // MARK: Helpers

    private var port: Int {
        URLComponents(string: issuer)?.port ?? 80
    }

    private static func parseScopes(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        return raw.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func redirect(to uri: String, items: [(String, String?)]) -> URL {
        guard var components = URLComponents(string: uri) else {
            return URL(string: uri)!
        }
        var queryItems = components.queryItems ?? []
        for (name, value) in items {
            guard let value else { continue }
            queryItems.removeAll { $0.name == name }
            queryItems.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = queryItems
        return components.url ?? URL(string: uri)!
    }

    private static func isAllowedRedirectURI(_ raw: String) -> Bool {
        guard raw.count <= 2048, let components = URLComponents(string: raw),
            let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
            components.fragment == nil
        else { return false }
        if scheme == "https" {
            return components.host?.isEmpty == false
        }
        if scheme == "http" {
            guard let host = components.host?.lowercased() else { return false }
            return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        }
        let forbidden: Set<String> = [
            "file", "javascript", "data", "about", "blob", "vbscript", "mailto", "tel", "ftp", "ws", "wss"
        ]
        return !forbidden.contains(scheme)
    }

    private static func isAcceptableResource(_ raw: String, port: Int) -> Bool {
        guard let components = URLComponents(string: raw),
            components.scheme?.lowercased() == "http",
            let host = components.host?.lowercased(),
            ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
            components.port == port
        else { return false }
        return components.path == "/mcp" || components.path == "/mcp/"
    }

    private static func randomToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
