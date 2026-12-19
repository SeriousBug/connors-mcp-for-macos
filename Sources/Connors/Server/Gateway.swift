import Foundation
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

// MARK: - Incoming request

struct GatewayRequest: Sendable {
    let method: String
    let uri: String
    let path: String
    let queryItems: [URLQueryItem]
    let headerFields: [(name: String, value: String)]
    let body: Data?

    init(method: String, uri: String, headerFields: [(name: String, value: String)], body: Data?) {
        self.method = method
        self.uri = uri
        self.headerFields = headerFields
        self.body = body

        let parsed: URLComponents?
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") {
            parsed = URLComponents(string: uri)
        } else {
            parsed = URLComponents(string: "http://127.0.0.1\(uri.hasPrefix("/") ? "" : "/")\(uri)")
        }
        let rawPath = parsed?.path ?? "/"
        path = rawPath.isEmpty ? "/" : rawPath
        queryItems = parsed?.queryItems ?? []
    }

    func header(_ name: String) -> String? {
        let values = headerFields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    var query: [String: String] {
        var result: [String: String] = [:]
        for item in queryItems where result[item.name] == nil {
            result[item.name] = item.value ?? ""
        }
        return result
    }

    var mcpRequest: MCP.HTTPRequest {
        MCP.HTTPRequest(method: method, headerFields: headerFields, body: body, path: path)
    }
}

// MARK: - Router

actor GatewayRouter {
    static let maxSessions = 100
    static let idleTimeout: TimeInterval = 600

    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        var inFlight = 0
    }

    let port: Int
    let oauth: OAuthStore
    private let makeServer: @Sendable () async -> Server
    private let presentAuthorization: @Sendable (PendingAuthorization) async -> Void

    private let issuer: String
    private let resource: String
    private let resourceMetadataURL: URL
    private let prmResponder: ProtectedResourceMetadataResponder
    private let bearerValidator: BearerTokenValidator
    private let originValidator: OriginValidator
    private let statelessTransport: StatelessHTTPServerTransport
    private var statelessServer: Server?
    private var sessions: [String: Session] = [:]
    private var pendingSessions = 0

    init(
        port: Int,
        oauth: OAuthStore,
        presentAuthorization: @escaping @Sendable (PendingAuthorization) async -> Void,
        makeServer: @escaping @Sendable () async -> Server
    ) {
        self.port = port
        self.oauth = oauth
        self.presentAuthorization = presentAuthorization
        self.makeServer = makeServer

        issuer = "http://127.0.0.1:\(port)"
        resource = "http://127.0.0.1:\(port)/mcp"
        resourceMetadataURL = URL(string: "http://127.0.0.1:\(port)/.well-known/oauth-protected-resource")!

        prmResponder = ProtectedResourceMetadataResponder(
            metadata: OAuthProtectedResourceMetadata(
                resource: resource,
                authorizationServers: [issuer],
                scopesSupported: OAuthStore.supportedScopes,
                bearerMethodsSupported: ["header"],
                resourceName: AppInfo.displayName))

        let oauth = oauth
        let resource = resource
        bearerValidator = BearerTokenValidator(
            resourceMetadataURL: resourceMetadataURL,
            resourceIdentifier: URL(string: resource)!,
            tokenVerifier: { token, _, _ in
                guard let record = await oauth.validateAccessToken(token) else {
                    return .invalidToken(errorDescription: "Unknown or expired access token")
                }
                return .valid(
                    BearerTokenInfo(
                        audience: [record.resource],
                        scopes: Set(record.scopes),
                        expiresAt: record.expiresAt))
            },
            challengeScopeProvider: { _, _ in Set(OAuthStore.supportedScopes) })

        originValidator = OriginValidator.localhost(port: port)

        statelessTransport = StatelessHTTPServerTransport(validators: [
            OriginValidator.localhost(port: port),
            AcceptHeaderValidator(mode: .requiresJSON),
            ContentTypeValidator(),
            ProtocolVersionValidator()
        ])
    }

    /// Validators used by the stateless (2026-07-28) transport, minus auth which
    /// is applied in front by the router.
    private var statelessValidators: [any HTTPRequestValidator] {
        [prmResponder, bearerValidator, originValidator,
         AcceptHeaderValidator(mode: .requiresJSON), ContentTypeValidator(), ProtocolVersionValidator()]
    }

    private var statefulValidators: [any HTTPRequestValidator] {
        [prmResponder, bearerValidator, originValidator,
         AcceptHeaderValidator(mode: .requiresEventStream), ContentTypeValidator(), ProtocolVersionValidator(),
         SessionValidator()]
    }

    func start() async throws {
        let transport = StatelessHTTPServerTransport(validators: statelessValidators)
        let server = await makeServer()
        try await server.start(transport: transport)
        statelessServer = server
        Task { await reapIdleSessions() }
    }

    func stop() async {
        for id in Array(sessions.keys) {
            await closeSession(id)
        }
        await statelessServer?.stop()
        statelessServer = nil
    }

    // MARK: Entry point

    func handle(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        switch request.path {
        case "/mcp":
            return await handleMCP(request)
        case "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp":
            if let response = prmResponder.response(to: request.mcpRequest) { return response }
            return notFound()
        case "/.well-known/oauth-authorization-server", "/.well-known/openid-configuration":
            guard request.method == "GET" || request.method == "HEAD" else {
                return methodNotAllowed("GET, HEAD")
            }
            return jsonResponse(oauth.authorizationServerMetadata, headers: noStoreHeaders)
        case "/authorize":
            return await handleAuthorize(request)
        case "/token":
            return await handleToken(request)
        case "/register":
            return await handleRegister(request)
        case "/revoke":
            return await handleRevoke(request)
        case "/health":
            return jsonResponse([
                "status": "ok",
                "name": AppInfo.mcpServerName,
                "mcp": "/mcp"
            ])
        default:
            return notFound()
        }
    }

    // MARK: MCP transport

    private func handleMCP(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        let mcpRequest = request.mcpRequest

        // 2026-07-28 stateless era.
        if mcpRequest.statelessProtocolVersion != nil {
            return await handleStatelessMCP(mcpRequest)
        }

        // Handshake era, existing session.
        if let id = mcpRequest.value(forHeader: HTTPHeaderName.sessionID) {
            let context = HTTPValidationContext(method: mcpRequest.method, sessionID: id)
            if let refused = await bearerValidator.validate(mcpRequest, context: context) { return refused }
            if let refused = originValidator.validate(mcpRequest, context: context) { return refused }
            guard let session = sessions[id] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            sessions[id]?.lastUsed = Date()
            sessions[id]?.inFlight += 1
            let response = await session.transport.handleRequest(mcpRequest)
            if mcpRequest.method == "DELETE", response.statusCode == 200 {
                await closeSession(id)
                return response
            }
            return tracked(response) { [weak self] in await self?.finished(id) }
        }

        // New handshake session: only a POST initialize creates one.
        guard mcpRequest.method == "POST", Self.isInitialize(mcpRequest.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }

        let context = HTTPValidationContext(method: mcpRequest.method, isInitializeRequest: true)
        if let refused = await bearerValidator.validate(mcpRequest, context: context) { return refused }
        if let refused = originValidator.validate(mcpRequest, context: context) { return refused }

        guard sessions.count + pendingSessions < Self.maxSessions else {
            return .error(statusCode: 503, .internalError("Too many sessions"))
        }
        pendingSessions += 1
        defer { pendingSessions -= 1 }

        let oauth = oauth
        let transport = StatefulHTTPServerTransport(
            validators: statefulValidators,
            sessionPrincipal: { request in
                await oauth.authorizedClientName(
                    for: request.value(forHeader: HTTPHeaderName.authorization))?.clientID
            })
        let server = await makeServer()
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }
        let response = await transport.handleRequest(mcpRequest)
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = Session(server: server, transport: transport, inFlight: 1)
            return tracked(response) { [weak self] in await self?.finished(id) }
        }
        await server.stop()
        return response
    }

    private func handleStatelessMCP(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // The stateless transport owns its own validators; attach auth results by
        // creating a transport per request is not necessary: the shared transport
        // validates origin/accept/content-type/version, while auth is checked here.
        let context = HTTPValidationContext(method: request.method)
        if let refused = await bearerValidator.validate(request, context: context) { return refused }
        if let refused = originValidator.validate(request, context: context) { return refused }
        return await statelessTransport.handleRequest(request)
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return message["method"] as? String == "initialize"
    }

    private nonisolated func tracked(
        _ response: MCP.HTTPResponse,
        onEnd: @escaping @Sendable () async -> Void
    ) -> MCP.HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(_ id: String) {
        sessions[id]?.inFlight -= 1
        sessions[id]?.lastUsed = Date()
    }

    private func closeSession(_ id: String) async {
        guard let session = sessions.removeValue(forKey: id) else { return }
        await session.server.stop()
    }

    private func reapIdleSessions() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                break
            }
            for id in Array(sessions.keys) {
                guard let session = sessions[id], session.inFlight == 0,
                    Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
                else { continue }
                await closeSession(id)
            }
        }
    }

    // MARK: Authorization server endpoints

    private func handleAuthorize(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        guard request.method == "GET" else { return methodNotAllowed("GET") }
        let present = presentAuthorization
        do {
            let redirect = try await oauth.beginAuthorization(parameters: request.query, present: present)
            return MCP.HTTPResponse(
                statusCode: 302,
                headers: ["Location": redirect.absoluteString, "Cache-Control": "no-store"],
                body: .empty)
        } catch let failure as OAuthFailure {
            return htmlError(status: failure.status, title: failure.code, message: failure.description)
        } catch {
            return htmlError(status: 500, title: "server_error", message: "\(error)")
        }
    }

    private func handleToken(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        guard request.method == "POST" else { return methodNotAllowed("POST") }
        let form = Self.parseForm(request.body)
        let basic = Self.basicCredentials(request.header("Authorization"))
        let clientID = basic?.clientID ?? form["client_id"] ?? ""
        let clientSecret = basic?.clientSecret ?? form["client_secret"]
        let grantType = form["grant_type"] ?? ""
        do {
            let tokens: TokenResponse
            switch grantType {
            case "authorization_code":
                guard let code = form["code"], let redirectURI = form["redirect_uri"],
                    let verifier = form["code_verifier"], !verifier.isEmpty
                else {
                    throw OAuthFailure(
                        status: 400, code: "invalid_request",
                        description: "code, redirect_uri and code_verifier are required.")
                }
                tokens = try await oauth.exchangeAuthorizationCode(
                    code: code, redirectURI: redirectURI, codeVerifier: verifier,
                    clientID: clientID, clientSecret: clientSecret)
            case "refresh_token":
                guard let refreshToken = form["refresh_token"], !refreshToken.isEmpty else {
                    throw OAuthFailure(
                        status: 400, code: "invalid_request", description: "refresh_token is required.")
                }
                tokens = try await oauth.refreshToken(
                    refreshToken, clientID: clientID, clientSecret: clientSecret)
            default:
                throw OAuthFailure(
                    status: 400, code: "unsupported_grant_type",
                    description: "Only authorization_code and refresh_token grants are supported.")
            }
            let payload: [String: Any] = [
                "access_token": tokens.accessToken,
                "token_type": tokens.tokenType,
                "expires_in": tokens.expiresIn,
                "refresh_token": tokens.refreshToken,
                "scope": tokens.scope
            ]
            return jsonResponse(payload, headers: noStoreHeaders)
        } catch let failure as OAuthFailure {
            var headers = noStoreHeaders
            if failure.code == "invalid_client" {
                headers["WWW-Authenticate"] = "Basic realm=\"\(AppInfo.shortName)\""
            }
            return jsonResponse(
                ["error": failure.code, "error_description": failure.description],
                status: failure.status, headers: headers)
        } catch {
            return jsonResponse(
                ["error": "server_error", "error_description": "\(error)"], status: 500,
                headers: noStoreHeaders)
        }
    }

    private func handleRegister(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        guard request.method == "POST" else { return methodNotAllowed("POST") }
        guard let body = request.body,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else {
            return jsonResponse(
                ["error": "invalid_client_metadata", "error_description": "Expected a JSON object body."],
                status: 400, headers: noStoreHeaders)
        }
        do {
            let response = try await oauth.registerClient(object)
            return jsonResponse(response, status: 201, headers: noStoreHeaders)
        } catch let failure as OAuthFailure {
            return jsonResponse(
                ["error": failure.code, "error_description": failure.description],
                status: failure.status, headers: noStoreHeaders)
        } catch {
            return jsonResponse(
                ["error": "server_error", "error_description": "\(error)"], status: 500,
                headers: noStoreHeaders)
        }
    }

    private func handleRevoke(_ request: GatewayRequest) async -> MCP.HTTPResponse {
        guard request.method == "POST" else { return methodNotAllowed("POST") }
        let form = Self.parseForm(request.body)
        let basic = Self.basicCredentials(request.header("Authorization"))
        let clientID = basic?.clientID ?? form["client_id"] ?? ""
        let clientSecret = basic?.clientSecret ?? form["client_secret"]
        if let token = form["token"] {
            await oauth.revoke(token: token, clientID: clientID, clientSecret: clientSecret)
        }
        return MCP.HTTPResponse(statusCode: 200, headers: noStoreHeaders, body: .empty)
    }

    // MARK: Response helpers

    private var noStoreHeaders: [String: String] {
        ["Content-Type": "application/json", "Cache-Control": "no-store", "Pragma": "no-cache"]
    }

    private func jsonResponse(
        _ object: Any, status: Int = 200, headers: [String: String] = [:]
    ) -> MCP.HTTPResponse {
        var allHeaders = headers
        if allHeaders["Content-Type"] == nil { allHeaders["Content-Type"] = "application/json" }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(statusCode: 500, .internalError("JSON encoding failed"))
        }
        return MCP.HTTPResponse(statusCode: status, headers: allHeaders, body: .data(data))
    }

    private func notFound() -> MCP.HTTPResponse {
        jsonResponse(["error": "not_found"], status: 404)
    }

    private func methodNotAllowed(_ allow: String) -> MCP.HTTPResponse {
        jsonResponse(["error": "method_not_allowed"], status: 405, headers: ["Allow": allow])
    }

    private func htmlError(status: Int, title: String, message: String) -> MCP.HTTPResponse {
        let escapedTitle = Self.escapeHTML(title)
        let escapedMessage = Self.escapeHTML(message)
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>\(Self.escapeHTML(AppInfo.displayName)) — \(escapedTitle)</title>
          <style>
            body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #111114; color: #f5f5f7;
                   display: grid; place-items: center; min-height: 100vh; margin: 0; }
            main { max-width: 520px; padding: 32px; background: #1c1c21; border-radius: 16px;
                   border: 1px solid #33333a; }
            h1 { font-size: 22px; margin: 0 0 12px; }
            p { color: #b8b8c2; line-height: 1.5; margin: 0; }
            code { background: #2a2a31; padding: 2px 6px; border-radius: 5px; }
          </style>
        </head>
        <body><main><h1>Connection failed: \(escapedTitle)</h1><p>\(escapedMessage)</p></main></body>
        </html>
        """
        return MCP.HTTPResponse(
            statusCode: status,
            headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"],
            body: .data(Data(html.utf8)))
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func parseForm(_ body: Data?) -> [String: String] {
        guard let body, let text = String(data: body, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = decodeFormComponent(String(parts[0]))
            let value = parts.count > 1 ? decodeFormComponent(String(parts[1])) : ""
            if !name.isEmpty { result[name] = value }
        }
        return result
    }

    private static func decodeFormComponent(_ value: String) -> String {
        value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
    }

    private static func basicCredentials(_ header: String?) -> (clientID: String, clientSecret: String)? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "basic",
            let data = Data(base64Encoded: String(parts[1])),
            let decoded = String(data: data, encoding: .utf8),
            let colon = decoded.firstIndex(of: ":")
        else { return nil }
        let id = String(decoded[..<colon]).removingPercentEncoding ?? String(decoded[..<colon])
        let secret = String(decoded[decoded.index(after: colon)...]).removingPercentEncoding
            ?? String(decoded[decoded.index(after: colon)...])
        return (id, secret)
    }
}

// MARK: - Gateway lifecycle

actor MCPGateway {
    let port: Int
    let oauth: OAuthStore
    private let router: GatewayRouter
    private var channel: Channel?
    private var group: MultiThreadedEventLoopGroup?

    init(
        port: Int,
        oauth: OAuthStore,
        presentAuthorization: @escaping @Sendable (PendingAuthorization) async -> Void,
        makeServer: @escaping @Sendable () async -> Server
    ) {
        self.port = port
        self.oauth = oauth
        router = GatewayRouter(
            port: port, oauth: oauth, presentAuthorization: presentAuthorization, makeServer: makeServer)
    }

    func start() async throws {
        try await router.start()

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        self.group = group
        let router = router
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(GatewayHTTPHandler(router: router))
                }
            }
        do {
            channel = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
        } catch {
            try? await group.shutdownGracefully()
            self.group = nil
            await router.stop()
            throw error
        }
    }

    func stop() async {
        if let channel {
            try? await channel.close()
            self.channel = nil
        }
        if let group {
            try? await group.shutdownGracefully()
            self.group = nil
        }
        await router.stop()
    }
}

// MARK: - SwiftNIO adapter

final class GatewayHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    static let maxBodySize = 4 << 20

    private let router: GatewayRouter
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var bodyTooLarge = false
    private var task: Task<Void, Never>?

    init(router: GatewayRouter) {
        self.router = router
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.clear()
            bodyTooLarge = false
        case .body(var chunk):
            guard !bodyTooLarge else { return }
            guard body.readableBytes + chunk.readableBytes <= Self.maxBodySize else {
                bodyTooLarge = true
                body.clear()
                return
            }
            body.writeBuffer(&chunk)
        case .end:
            guard let head else { return }
            if bodyTooLarge {
                let response = MCP.HTTPResponse.error(
                    statusCode: 413, .invalidRequest("Request body too large"))
                nonisolated(unsafe) let context = context
                task = Task {
                    await self.write(response, version: head.version, method: head.method, context: context)
                    guard !Task.isCancelled else { return }
                    context.eventLoop.execute { context.close(promise: nil) }
                }
                return
            }
            let bytes = body.readableBytes > 0 ? body.getBytes(at: body.readerIndex, length: body.readableBytes) : nil
            let request = GatewayRequest(
                method: head.method.rawValue,
                uri: head.uri,
                headerFields: Array(head.headers),
                body: bytes.map { Data($0) })
            nonisolated(unsafe) let context = context
            task = Task {
                let response = await self.router.handle(request)
                await self.write(response, version: head.version, method: head.method, context: context)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        context.fireChannelInactive()
    }

    private func write(
        _ response: MCP.HTTPResponse,
        version: HTTPVersion,
        method: HTTPMethod,
        context: ChannelHandlerContext
    ) async {
        nonisolated(unsafe) let context = context
        let responseHead = HTTPResponseHead(
            version: version,
            status: HTTPResponseStatus(statusCode: response.statusCode),
            headers: HTTPHeaders(response.headers.map { ($0.key, $0.value) }))

        // Schedule writes without a completion promise: the gateway may stop
        // while a response is streaming, and NIO crashes on any promise submitted
        // to a shut-down event loop. Dropped tasks are harmless once the channel
        // is closed.
        let send: @Sendable (HTTPServerResponsePart) -> Void = { part in
            guard !Task.isCancelled else { return }
            nonisolated(unsafe) let handler = self
            context.eventLoop.execute {
                context.writeAndFlush(handler.wrapOutboundOut(part), promise: nil)
            }
        }
        do {
            send(.head(responseHead))
            if method != .HEAD {
                switch response.body {
                case .empty:
                    break
                case .data(let data):
                    send(.body(.byteBuffer(ByteBuffer(bytes: data))))
                case .stream(let events):
                    for try await chunk in events {
                        guard !Task.isCancelled else { break }
                        send(.body(.byteBuffer(ByteBuffer(bytes: chunk))))
                    }
                }
            }
        } catch {
            // The client went away or the stream failed; finish the response below.
        }
        if !Task.isCancelled {
            context.eventLoop.execute {
                context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
            }
        }
    }
}
