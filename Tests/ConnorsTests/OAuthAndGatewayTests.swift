import CryptoKit
import Foundation
import MCP
import Testing

@testable import Connors

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("connors-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func pkce(verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
}

private func authorizationParameters(
    clientID: String, redirectURI: String, verifier: String, state: String = "state-123"
) -> [String: String] {
    [
        "response_type": "code",
        "client_id": clientID,
        "redirect_uri": redirectURI,
        "scope": "mcp",
        "state": state,
        "code_challenge": pkce(verifier: verifier),
        "code_challenge_method": "S256",
        "resource": "http://127.0.0.1:18765/mcp",
    ]
}

private func waitForPending(_ store: OAuthStore, count: Int = 1) async throws -> [PendingAuthorization] {
    for _ in 0..<200 {
        let pending = await store.pendingAuthorizations()
        if pending.count >= count { return pending }
        try await Task.sleep(for: .milliseconds(10))
    }
    return await store.pendingAuthorizations()
}

private func queryValue(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == name })?.value
}

private func formEncode(_ values: [String: String]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let string = values.map { key, value in
        let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
        let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(string.utf8)
}

private func expectOAuthFailure(_ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected an OAuthFailure, but no error was thrown.")
    } catch is OAuthFailure {
        return
    } catch {
        Issue.record("Expected OAuthFailure, got \(error).")
    }
}

// MARK: - OAuth store

@Suite("OAuth store")
struct OAuthStoreTests {
    @Test("Authorization code + PKCE, refresh rotation, revocation")
    func fullFlow() async throws {
        let directory = try temporaryDirectory()
        let store = OAuthStore(port: 18765, storageDirectory: directory)

        let registration = try await store.registerClient([
            "client_name": "Test Client",
            "redirect_uris": ["http://127.0.0.1:9999/callback"],
            "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
        ])
        let clientID = try #require(registration["client_id"] as? String)
        #expect(registration["client_secret"] == nil)

        let verifier = "test-verifier-\(UUID().uuidString)"
        let parameters = authorizationParameters(
            clientID: clientID, redirectURI: "http://127.0.0.1:9999/callback",
            verifier: verifier)
        let authorizeTask = Task {
            try await store.beginAuthorization(parameters: parameters, present: { _ in })
        }
        let pending = try await waitForPending(store)
        #expect(pending.count == 1)
        #expect(pending[0].clientName == "Test Client")
        #expect(pending[0].scopes == ["mcp"])
        await store.resolveAuthorization(id: pending[0].id, approved: true)

        let redirect = try await authorizeTask.value
        let code = try #require(queryValue(redirect, "code"))
        #expect(queryValue(redirect, "state") == "state-123")
        #expect(queryValue(redirect, "iss") == "http://127.0.0.1:18765")

        let tokens = try await store.exchangeAuthorizationCode(
            code: code, redirectURI: "http://127.0.0.1:9999/callback", codeVerifier: verifier,
            clientID: clientID, clientSecret: nil)
        #expect(tokens.tokenType == "Bearer")
        #expect(tokens.expiresIn == 3600)
        #expect(tokens.scope == "mcp")

        let record = await store.validateAccessToken(tokens.accessToken)
        #expect(record?.clientID == clientID)
        #expect(record?.resource == "http://127.0.0.1:18765/mcp")
        #expect(await store.validateAccessToken("not-a-token") == nil)

        let info = await store.clientInfo(for: tokens.accessToken)
        #expect(info?.name == "Test Client")

        // Authorization codes are single-use.
        await expectOAuthFailure {
            _ = try await store.exchangeAuthorizationCode(
                code: code, redirectURI: "http://127.0.0.1:9999/callback", codeVerifier: verifier,
                clientID: clientID, clientSecret: nil)
        }

        // Refresh rotates the refresh token.
        let refreshed = try await store.refreshToken(
            tokens.refreshToken, clientID: clientID, clientSecret: nil)
        #expect(refreshed.accessToken != tokens.accessToken)
        #expect(refreshed.refreshToken != tokens.refreshToken)
        #expect(await store.validateAccessToken(refreshed.accessToken) != nil)
        await expectOAuthFailure {
            _ = try await store.refreshToken(
                tokens.refreshToken, clientID: clientID, clientSecret: nil)
        }

        await store.revoke(
            token: refreshed.accessToken, clientID: clientID, clientSecret: nil)
        #expect(await store.validateAccessToken(refreshed.accessToken) == nil)

        // Persistence survives a new store instance.
        let reloaded = OAuthStore(port: 18765, storageDirectory: directory)
        #expect(await reloaded.validateAccessToken(tokens.accessToken) != nil)
        #expect(await reloaded.connectedClients().count == 1)
    }

    @Test("Denied authorization redirects with access_denied")
    func deniedAuthorization() async throws {
        let directory = try temporaryDirectory()
        let store = OAuthStore(port: 18765, storageDirectory: directory)
        let registration = try await store.registerClient([
            "client_name": "Denied Client",
            "redirect_uris": ["http://127.0.0.1:9999/callback"],
        ])
        let clientID = try #require(registration["client_id"] as? String)
        let parameters = authorizationParameters(
            clientID: clientID, redirectURI: "http://127.0.0.1:9999/callback",
            verifier: "verifier", state: "deny-state")
        let authorizeTask = Task {
            try await store.beginAuthorization(parameters: parameters, present: { _ in })
        }
        let pending = try await waitForPending(store)
        await store.resolveAuthorization(id: pending[0].id, approved: false)
        let redirect = try await authorizeTask.value
        #expect(queryValue(redirect, "error") == "access_denied")
        #expect(queryValue(redirect, "state") == "deny-state")
        #expect(queryValue(redirect, "code") == nil)
    }

    @Test("Confidential client authentication and PKCE checks")
    func confidentialClient() async throws {
        let directory = try temporaryDirectory()
        let store = OAuthStore(port: 18765, storageDirectory: directory)
        let registration = try await store.registerClient([
            "client_name": "Confidential Client",
            "redirect_uris": ["http://127.0.0.1:9999/callback"],
            "token_endpoint_auth_method": "client_secret_post",
        ])
        let clientID = try #require(registration["client_id"] as? String)
        let secret = try #require(registration["client_secret"] as? String)

        let verifier = "confidential-verifier"
        let parameters = authorizationParameters(
            clientID: clientID, redirectURI: "http://127.0.0.1:9999/callback",
            verifier: verifier)
        let authorizeTask = Task {
            try await store.beginAuthorization(parameters: parameters, present: { _ in })
        }
        let pending = try await waitForPending(store)
        await store.resolveAuthorization(id: pending[0].id, approved: true)
        let redirect = try await authorizeTask.value
        let code = try #require(queryValue(redirect, "code"))

        // Missing secret fails.
        await expectOAuthFailure {
            _ = try await store.exchangeAuthorizationCode(
                code: code, redirectURI: "http://127.0.0.1:9999/callback", codeVerifier: verifier,
                clientID: clientID, clientSecret: nil)
        }
        // The failed attempt consumed the code, so get a fresh one.
        let secondTask = Task {
            try await store.beginAuthorization(parameters: parameters, present: { _ in })
        }
        let secondPending = try await waitForPending(store)
        await store.resolveAuthorization(id: secondPending[0].id, approved: true)
        let secondRedirect = try await secondTask.value
        let secondCode = try #require(queryValue(secondRedirect, "code"))

        await expectOAuthFailure {
            _ = try await store.exchangeAuthorizationCode(
                code: secondCode, redirectURI: "http://127.0.0.1:9999/callback",
                codeVerifier: "wrong-verifier", clientID: clientID, clientSecret: secret)
        }
        let thirdTask = Task {
            try await store.beginAuthorization(parameters: parameters, present: { _ in })
        }
        let thirdPending = try await waitForPending(store)
        await store.resolveAuthorization(id: thirdPending[0].id, approved: true)
        let thirdRedirect = try await thirdTask.value
        let thirdCode = try #require(queryValue(thirdRedirect, "code"))
        let tokens = try await store.exchangeAuthorizationCode(
            code: thirdCode, redirectURI: "http://127.0.0.1:9999/callback",
            codeVerifier: verifier, clientID: clientID, clientSecret: secret)
        #expect(await store.validateAccessToken(tokens.accessToken) != nil)
    }

    @Test("Validation rejects unknown redirect URIs and non-loopback HTTP")
    func registrationValidation() async throws {
        let directory = try temporaryDirectory()
        let store = OAuthStore(port: 18765, storageDirectory: directory)
        await expectOAuthFailure {
            _ = try await store.registerClient([
                "client_name": "Bad",
                "redirect_uris": ["http://example.com/callback"],
            ])
        }
        await expectOAuthFailure {
            _ = try await store.registerClient([
                "client_name": "Bad",
                "redirect_uris": ["javascript:alert(1)"],
            ])
        }
        let registration = try await store.registerClient([
            "client_name": "Good",
            "redirect_uris": ["https://client.example/callback", "cursor://callback"],
        ])
        #expect(registration["client_id"] is String)
    }
}

// MARK: - Gateway + MCP client

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@Suite("Gateway integration")
struct GatewayIntegrationTests {
    @Test("End-to-end OAuth authorization and MCP tools/list + tools/call")
    func endToEndMCP() async throws {
        let port = 18766
        let directory = try temporaryDirectory()
        let oauth = OAuthStore(port: port, storageDirectory: directory)
        let control = await MainActor.run { ControlCenter() }

        let gateway = MCPGateway(
            port: port,
            oauth: oauth,
            presentAuthorization: { request in
                try? await Task.sleep(for: .milliseconds(30))
                await oauth.resolveAuthorization(id: request.id, approved: true)
            },
            makeServer: {
                await MCPService.makeServer(control: control, oauth: oauth)
            })
        try await gateway.start()
        do {
            let base = "http://127.0.0.1:\(port)"
            let session = URLSession(configuration: .ephemeral)

            // Discovery documents.
            // Destructure URLSession results positionally: some SDK versions label
            // the (Data, URLResponse) tuple and some do not.
            let (_, healthResponse) = try await session.data(from: URL(string: "\(base)/health")!)
            #expect((healthResponse as? HTTPURLResponse)?.statusCode == 200)

            let (prmData, _) = try await session.data(
                from: URL(string: "\(base)/.well-known/oauth-protected-resource")!)
            let prmObject = try #require(
                JSONSerialization.jsonObject(with: prmData) as? [String: Any])
            #expect(prmObject["resource"] as? String == "\(base)/mcp")

            // Unauthenticated MCP request gets a Bearer challenge.
            var challengeRequest = URLRequest(url: URL(string: "\(base)/mcp")!)
            challengeRequest.httpMethod = "POST"
            challengeRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            challengeRequest.setValue(
                "application/json, text/event-stream", forHTTPHeaderField: "Accept")
            challengeRequest.httpBody = Data(
                """
                {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
                """.utf8)
            let (_, challengeResponse) = try await session.data(for: challengeRequest)
            #expect((challengeResponse as? HTTPURLResponse)?.statusCode == 401)
            let wwwAuth = (challengeResponse as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
            #expect(wwwAuth.contains("resource_metadata="))

            // Dynamic client registration.
            let redirectURI = "http://127.0.0.1:19999/callback"
            var registerRequest = URLRequest(url: URL(string: "\(base)/register")!)
            registerRequest.httpMethod = "POST"
            registerRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            registerRequest.httpBody = try JSONSerialization.data(withJSONObject: [
                "client_name": "Integration Test",
                "redirect_uris": [redirectURI],
                "token_endpoint_auth_method": "none",
            ])
            let (registerData, registerResponse) = try await session.data(for: registerRequest)
            #expect((registerResponse as? HTTPURLResponse)?.statusCode == 201)
            let registration = try #require(
                JSONSerialization.jsonObject(with: registerData) as? [String: Any])
            let clientID = try #require(registration["client_id"] as? String)

            // Authorization request; the presenter auto-approves.
            let verifier = "integration-verifier-\(UUID().uuidString)"
            var components = URLComponents(string: "\(base)/authorize")!
            components.queryItems = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: clientID),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "scope", value: "mcp"),
                URLQueryItem(name: "state", value: "integration-state"),
                URLQueryItem(name: "code_challenge", value: pkce(verifier: verifier)),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "resource", value: "\(base)/mcp"),
            ]
            let (_, authorizeResult) = try await session.data(
                for: URLRequest(url: components.url!), delegate: NoRedirectDelegate())
            let authorizeResponse = try #require(authorizeResult as? HTTPURLResponse)
            #expect(authorizeResponse.statusCode == 302)
            let location = try #require(authorizeResponse.value(forHTTPHeaderField: "Location"))
            let redirect = try #require(URL(string: location))
            let code = try #require(queryValue(redirect, "code"))
            #expect(queryValue(redirect, "state") == "integration-state")

            // Token exchange.
            var tokenRequest = URLRequest(url: URL(string: "\(base)/token")!)
            tokenRequest.httpMethod = "POST"
            tokenRequest.setValue(
                "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            tokenRequest.httpBody = formEncode([
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": redirectURI,
                "client_id": clientID,
                "code_verifier": verifier,
            ])
            let (tokenData, tokenResponse) = try await session.data(for: tokenRequest)
            #expect((tokenResponse as? HTTPURLResponse)?.statusCode == 200)
            let tokenObject = try #require(
                JSONSerialization.jsonObject(with: tokenData) as? [String: Any])
            let accessToken = try #require(tokenObject["access_token"] as? String)
            #expect(tokenObject["token_type"] as? String == "Bearer")

            // Connect with the official MCP Swift SDK client.
            let transport = HTTPClientTransport(
                endpoint: URL(string: "\(base)/mcp")!,
                requestModifier: { request in
                    request.setValue(
                        "Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                })
            let client = Client(name: "connors-tests", version: "0.1.0")
            try await client.connect(transport: transport)

            let toolList = try await client.listTools()
            let names = Set(toolList.tools.map(\.name))
            #expect(names.contains("list_apps"))
            #expect(names.contains("get_app_state"))
            #expect(names.contains("start_computer_use"))
            #expect(names.contains("screen_click"))
            #expect(toolList.tools.count == 23)

            let apps = try await client.callTool(name: "list_apps", arguments: [:])
            #expect(apps.isError == false)
            #expect(apps.content.first?.textValue?.isEmpty == false)

            let status = try await client.callTool(
                name: "computer_use_status", arguments: [:])
            #expect(status.isError == false)
            #expect(
                status.content.first?.textValue?.contains("Computer takeover: not active")
                    == true)

            await client.disconnect()
        } catch {
            await gateway.stop()
            throw error
        }
        await gateway.stop()
    }
}
