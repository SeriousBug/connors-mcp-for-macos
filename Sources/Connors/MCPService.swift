import Foundation
import MCP

/// Builds the MCP server and its tools. Every tool resolves the calling OAuth client
/// from the bearer token attached to its HTTP request, so app grants and computer
/// takeover are scoped to that client.
enum MCPService {
    static let serverName = AppInfo.mcpServerName
    static let serverVersion = AppInfo.version

    @MainActor
    static func makeServer(control: ControlCenter, oauth: OAuthStore) async -> Server {
        let server = Server(name: serverName, version: serverVersion)

        @Sendable func resolveIdentity(_ context: Server.HandlerContext) async -> ClientIdentity {
            if let authorization = context.httpRequest?.value(forHeader: "Authorization"),
                let info = await oauth.authorizedClientName(for: authorization)
            {
                return ClientIdentity(clientID: info.clientID, clientName: info.name)
            }
            let fallbackName = context.clientInfo?.name ?? "MCP client"
            return ClientIdentity(clientID: "fallback:\(fallbackName)", clientName: fallbackName)
        }

        func register(
            _ tool: Tool,
            handler: @escaping @Sendable (ClientIdentity, [String: Value]) async throws
                -> ControlResult
        ) async {
            await server.addTool(tool) { arguments, context in
                let identity = await resolveIdentity(context)
                let appLabel = arguments["app"]?.stringValue
                do {
                    let result = try await handler(identity, arguments)
                    await control.record(
                        clientName: identity.clientName, tool: tool.name, appName: appLabel,
                        summary: summarize(result.text), outcome: .ok)
                    var content: [Tool.Content] = [.text(result.text)]
                    if let image = result.imageJPEG {
                        content.append(.image(image, mimeType: "image/jpeg"))
                    }
                    return CallTool.Result(content: content)
                } catch {
                    let message = errorMessage(error)
                    let outcome: ActivityOutcome
                    switch error {
                    case ControlError.deniedApp, ControlError.deniedTakeover,
                        ControlError.takeoverStopped, ControlError.emergencyStopped:
                        outcome = .denied
                    default:
                        outcome = .error
                    }
                    await control.record(
                        clientName: identity.clientName, tool: tool.name, appName: appLabel,
                        summary: summarize(message), outcome: outcome)
                    return CallTool.Result.error(message)
                }
            }
        }

        // MARK: Schemas

        let appName: Value = [
            "type": "string",
            "description":
                "The app's name, bundle ID, or `pid <n>`, like `Safari`, `com.apple.Safari`, or `pid 1234`. `list_apps` lists running apps with their pids.",
        ]
        let ref: Value = [
            "type": "string",
            "description": "An element ref like `e12` from the last `get_app_state` for this client.",
        ]
        let modifiers: Value = [
            "type": "array",
            "items": ["type": "string", "enum": ["cmd", "shift", "option", "ctrl"]],
            "description": "Modifier keys to hold with the action, like [\"cmd\"] or [\"shift\", \"option\"].",
        ]
        let global: Value = [
            "type": "boolean",
            "description":
                "Use the real mouse/keyboard via computer takeover. Asks the user for takeover approval first if it is not already active.",
        ]
        let direction: Value = [
            "type": "string", "enum": ["up", "down", "left", "right"],
            "description": "Direction to scroll.",
        ]
        let button: Value = [
            "type": "string", "enum": ["left", "right"],
            "description": "Mouse button. Defaults to left.",
        ]

        func makeTool(
            name: String, title: String, description: String, inputSchema: Value
        ) -> Tool {
            Tool(name: name, description: description, inputSchema: inputSchema, title: title)
        }

        func schema(_ properties: [String: Value], required: [String] = []) -> Value {
            [
                "type": "object",
                "properties": .object(properties),
                "required": .array(required.map { .string($0) }),
            ]
        }

        // MARK: Discovery / status

        await register(
            makeTool(
                name: "list_apps",
                title: "List running apps",
                description:
                    "Lists running apps on this Mac with bundle IDs, pids, and whether this client may control each. Needs no approval.",
                inputSchema: schema([:]))
        ) { identity, _ in
            await MainActor.run { control.listApps(identity: identity) }
        }

        await register(
            makeTool(
                name: "computer_use_status",
                title: "Computer use status",
                description:
                    "Reports whether computer takeover is active or paused, whether the emergency stop is active, the action delay, and the safety controls. Needs no approval.",
                inputSchema: schema([:]))
        ) { identity, _ in
            await MainActor.run { control.computerUseStatus(identity: identity) }
        }

        await register(
            makeTool(
                name: "wait",
                title: "Wait",
                description: "Waits for a number of seconds (up to 30), for animations or page loads.",
                inputSchema: schema([
                    "seconds": [
                        "type": "number", "description": "How long to wait, up to 30 seconds. Defaults to 1."
                    ]
                ]))
        ) { _, args in
            let seconds = try doubleArg(args, "seconds", default: 1)
            return try await control.waitTool(seconds: seconds)
        }

        // MARK: App access

        await register(
            makeTool(
                name: "get_app_windows",
                title: "List app windows",
                description:
                    "Lists an app's windows with titles and frames, including covered windows and windows on other Spaces. Untitled off-screen auxiliary windows created by macOS (menu-bar helper surfaces and the like) are hidden by default; set `include_auxiliary: true` to include them. The first call that names an app asks the user to allow this client to access it.",
                inputSchema: schema([
                    "app": appName,
                    "include_auxiliary": [
                        "type": "boolean",
                        "description":
                            "Include untitled off-screen auxiliary windows macOS creates for the app, such as per-display menu-bar surfaces. Defaults to false.",
                    ],
                ], required: ["app"]))
        ) { identity, args in
            let app = try requiredString(args, "app")
            return try await control.appWindows(
                identity: identity, query: app,
                includeAuxiliary: boolArg(args, "include_auxiliary", default: false))
        }

        await register(
            makeTool(
                name: "get_app_state",
                title: "Read app accessibility tree",
                description:
                    "Returns an app's windows as a text accessibility tree. Elements you can act on have refs like `e12`. Take a new snapshot after the app changes; refs last until the next snapshot. Very large trees are truncated at 1500 elements and secure fields are not readable. Well-known secrets that an app shows in plain text (API keys, tokens, private keys, card numbers, US social security numbers) are replaced with `[hidden: …]` placeholders. The first call that names an app asks the user to allow this client access.",
                inputSchema: schema(["app": appName], required: ["app"]))
        ) { identity, args in
            let app = try requiredString(args, "app")
            return try await control.appState(identity: identity, query: app)
        }

        await register(
            makeTool(
                name: "screenshot_app",
                title: "Screenshot an app",
                description:
                    "Takes a JPEG screenshot of one of an app's windows, even when other windows cover it. Use this when the accessibility tree does not show what you need. The first call that names an app asks the user to allow access.",
                inputSchema: schema([
                    "app": appName,
                    "window": [
                        "type": "string",
                        "description": "Part of a window title from `get_app_windows`. Defaults to the app's largest on-screen window.",
                    ],
                ], required: ["app"]))
        ) { identity, args in
            let app = try requiredString(args, "app")
            let window = args["window"]?.stringValue
            return try await control.appScreenshot(identity: identity, query: app, windowTitle: window)
        }

        // MARK: App actions

        await register(
            makeTool(
                name: "click",
                title: "Click an element",
                description:
                    "Clicks an element from `get_app_state` by its ref. The user sees a mock cursor, a highlight, and a short delay before the click, and can pause or stop computer use meanwhile. Uses accessibility actions where possible; falls back to mouse events sent to the app. Set `global: true` only if the normal route fails, since it needs computer takeover approval. Take a new snapshot afterwards.",
                inputSchema: schema([
                    "app": appName, "ref": ref,
                    "button": button,
                    "double": ["type": "boolean", "description": "Double-click. Defaults to false."],
                    "modifiers": modifiers,
                    "global": global,
                ], required: ["app", "ref"]))
        ) { identity, args in
            try await control.click(
                identity: identity,
                query: try requiredString(args, "app"),
                ref: try requiredString(args, "ref"),
                button: args["button"]?.stringValue,
                double: boolArg(args, "double", default: false),
                modifiers: stringArray(args, "modifiers"),
                global: boolArg(args, "global", default: false))
        }

        await register(
            makeTool(
                name: "type_text",
                title: "Type text into an app",
                description:
                    "Types text into an element from `get_app_state`, or into the app's focused field when `ref` is omitted. Never types into secure fields such as passwords. Set `submit: true` to press Return afterwards. Set `global: true` to use the real keyboard via computer takeover.",
                inputSchema: schema([
                    "app": appName, "ref": ref,
                    "text": ["type": "string", "description": "The text to insert."],
                    "submit": [
                        "type": "boolean", "description": "Press Return after typing. Defaults to false."
                    ],
                    "global": global,
                ], required: ["app", "text"]))
        ) { identity, args in
            try await control.typeText(
                identity: identity,
                query: try requiredString(args, "app"),
                text: try requiredString(args, "text"),
                ref: args["ref"]?.stringValue,
                submit: boolArg(args, "submit", default: false),
                global: boolArg(args, "global", default: false))
        }

        await register(
            makeTool(
                name: "press_key",
                title: "Press a key or shortcut",
                description:
                    "Presses a key or shortcut in an app, like `Return`, `Escape`, `Tab`, `Space`, `Delete`, arrows, `cmd+s`, `cmd+shift+z`, or F1-F12. The user sees a short delay before it runs. Set `global: true` to use the real keyboard via computer takeover.",
                inputSchema: schema([
                    "app": appName,
                    "key": [
                        "type": "string",
                        "description":
                            "A key name or `modifier+key` combination, like `cmd+s` or `Return`.",
                    ],
                    "global": global,
                ], required: ["app", "key"]))
        ) { identity, args in
            try await control.pressKey(
                identity: identity,
                query: try requiredString(args, "app"),
                key: try requiredString(args, "key"),
                global: boolArg(args, "global", default: false))
        }

        await register(
            makeTool(
                name: "scroll",
                title: "Scroll in an app",
                description:
                    "Scrolls an element from `get_app_state`, or the app's front window when `ref` is omitted. Uses events sent to the app, not the real pointer. Take a new snapshot afterwards if content changes.",
                inputSchema: schema([
                    "app": appName, "ref": ref,
                    "direction": direction,
                    "amount": [
                        "type": "number", "description": "Lines to scroll. Defaults to 10, max 200."
                    ],
                ], required: ["app", "direction"]))
        ) { identity, args in
            try await control.scroll(
                identity: identity,
                query: try requiredString(args, "app"),
                direction: try requiredString(args, "direction"),
                amount: intArg(args, "amount", default: 10),
                ref: args["ref"]?.stringValue)
        }

        await register(
            makeTool(
                name: "hover",
                title: "Hover over an element",
                description:
                    "Moves the pointer over an element from `get_app_state` without clicking, for tooltips and menus that open on hover. Uses app-directed events, not the real pointer.",
                inputSchema: schema(["app": appName, "ref": ref], required: ["app", "ref"]))
        ) { identity, args in
            try await control.hover(
                identity: identity,
                query: try requiredString(args, "app"),
                ref: try requiredString(args, "ref"))
        }

        await register(
            makeTool(
                name: "drag",
                title: "Drag between elements",
                description:
                    "Drags from one element from `get_app_state` to another, for drag and drop or selecting by dragging. Modifiers such as shift or option apply to the drag. For free-form screen coordinates, use `start_computer_use` and `screen_drag`.",
                inputSchema: schema([
                    "app": appName,
                    "from_ref": ["type": "string", "description": "The element to press on."],
                    "to_ref": ["type": "string", "description": "The element to drop on."],
                    "modifiers": modifiers,
                ], required: ["app", "from_ref", "to_ref"]))
        ) { identity, args in
            try await control.drag(
                identity: identity,
                query: try requiredString(args, "app"),
                fromRef: try requiredString(args, "from_ref"),
                toRef: try requiredString(args, "to_ref"),
                modifiers: stringArray(args, "modifiers"))
        }

        await register(
            makeTool(
                name: "select_menu_item",
                title: "Choose a menu item",
                description:
                    "Chooses an item from an app's menu bar without opening the menu, like [\"File\", \"Export\", \"PDF\"]. Takes a new snapshot afterwards to see what changed.",
                inputSchema: schema([
                    "app": appName,
                    "path": [
                        "type": "array", "items": ["type": "string"],
                        "description": "Menu titles from the top level down to the item.",
                    ],
                ], required: ["app", "path"]))
        ) { identity, args in
            try await control.selectMenuItem(
                identity: identity,
                query: try requiredString(args, "app"),
                path: try requiredStringArray(args, "path"))
        }

        await register(
            makeTool(
                name: "launch_app",
                title: "Launch an app",
                description:
                    "Starts an installed app that is not running, in the background. The first call asks the user to allow access to that app.",
                inputSchema: schema(["app": appName], required: ["app"]))
        ) { identity, args in
            try await control.launchApp(
                identity: identity, query: try requiredString(args, "app"))
        }

        // MARK: Computer takeover

        await register(
            makeTool(
                name: "start_computer_use",
                title: "Start computer takeover",
                description:
                    "Asks the user to approve controlling the real mouse and keyboard anywhere on the Mac. Use this for apps accessibility cannot drive, system UI, or free-form screen coordinates. While active, the user sees a marked screen and you must use the `screen_*` tools. If the user moves the mouse or uses the keyboard, takeover pauses and the user decides whether to keep going or stop. The user's configured stop shortcut (Command-Esc by default) cuts it off immediately. Takeover lasts until `stop_computer_use`, the user stops it, or the client disconnects.",
                inputSchema: schema([
                    "reason": [
                        "type": "string",
                        "description":
                            "Short, plain-language description of what you want to do, shown to the user in the approval prompt.",
                    ]
                ]))
        ) { identity, args in
            try await control.startComputerUse(
                identity: identity, reason: args["reason"]?.stringValue)
        }

        await register(
            makeTool(
                name: "stop_computer_use",
                title: "Stop computer takeover",
                description:
                    "Ends this client's active computer takeover and restores the user's pointer. Always call this when done with `screen_*` tools.",
                inputSchema: schema([:]))
        ) { identity, _ in
            try await control.stopComputerUse(identity: identity)
        }

        await register(
            makeTool(
                name: "screen_screenshot",
                title: "Screenshot the screen",
                description:
                    "Takes a JPEG screenshot of the main display with the real pointer hidden. Requires active computer takeover (`start_computer_use`).",
                inputSchema: schema([:]))
        ) { identity, _ in
            try await control.screenScreenshot(identity: identity)
        }

        await register(
            makeTool(
                name: "screen_move",
                title: "Move the real pointer",
                description:
                    "Moves the real pointer to screen coordinates (x, y), with the origin at the top-left of the main display, in points. Shows the mock cursor and delay first. Requires active computer takeover.",
                inputSchema: schema([
                    "x": ["type": "number", "description": "X coordinate in points from the left."],
                    "y": ["type": "number", "description": "Y coordinate in points from the top."],
                ], required: ["x", "y"]))
        ) { identity, args in
            try await control.screenMove(
                identity: identity,
                x: try doubleArg(args, "x"),
                y: try doubleArg(args, "y"))
        }

        await register(
            makeTool(
                name: "screen_click",
                title: "Click at screen coordinates",
                description:
                    "Clicks at screen coordinates (x, y), origin top-left of the main display, in points, with the real mouse. Shows the mock cursor and delay first. Requires active computer takeover.",
                inputSchema: schema([
                    "x": ["type": "number", "description": "X coordinate in points from the left."],
                    "y": ["type": "number", "description": "Y coordinate in points from the top."],
                    "button": button,
                    "double": ["type": "boolean", "description": "Double-click. Defaults to false."],
                    "modifiers": modifiers,
                ], required: ["x", "y"]))
        ) { identity, args in
            try await control.screenClick(
                identity: identity,
                x: try doubleArg(args, "x"),
                y: try doubleArg(args, "y"),
                button: args["button"]?.stringValue,
                double: boolArg(args, "double", default: false),
                modifiers: stringArray(args, "modifiers"))
        }

        await register(
            makeTool(
                name: "screen_drag",
                title: "Drag at screen coordinates",
                description:
                    "Presses the left mouse button at (from_x, from_y), moves to (to_x, to_y) in steps, and releases, using the real mouse. Coordinates are points from the top-left of the main display. Requires active computer takeover.",
                inputSchema: schema([
                    "from_x": ["type": "number"],
                    "from_y": ["type": "number"],
                    "to_x": ["type": "number"],
                    "to_y": ["type": "number"],
                    "modifiers": modifiers,
                ], required: ["from_x", "from_y", "to_x", "to_y"]))
        ) { identity, args in
            try await control.screenDrag(
                identity: identity,
                fromX: try doubleArg(args, "from_x"),
                fromY: try doubleArg(args, "from_y"),
                toX: try doubleArg(args, "to_x"),
                toY: try doubleArg(args, "to_y"),
                modifiers: stringArray(args, "modifiers"))
        }

        await register(
            makeTool(
                name: "screen_scroll",
                title: "Scroll at screen coordinates",
                description:
                    "Scrolls the real scroll wheel at (x, y), or at the current pointer location when x/y are omitted. Requires active computer takeover.",
                inputSchema: schema([
                    "x": ["type": "number", "description": "Optional X coordinate in points."],
                    "y": ["type": "number", "description": "Optional Y coordinate in points."],
                    "direction": direction,
                    "amount": [
                        "type": "number", "description": "Lines to scroll. Defaults to 10, max 200."
                    ],
                ], required: ["direction"]))
        ) { identity, args in
            try await control.screenScroll(
                identity: identity,
                x: args["x"]?.numberValue,
                y: args["y"]?.numberValue,
                direction: try requiredString(args, "direction"),
                amount: intArg(args, "amount", default: 10))
        }

        await register(
            makeTool(
                name: "screen_type_text",
                title: "Type text with the real keyboard",
                description:
                    "Types text with the real keyboard into whatever has focus. Never use this for passwords or secrets. Requires active computer takeover.",
                inputSchema: schema([
                    "text": ["type": "string", "description": "The text to type."]
                ], required: ["text"]))
        ) { identity, args in
            try await control.screenTypeText(
                identity: identity, text: try requiredString(args, "text"))
        }

        await register(
            makeTool(
                name: "screen_press_key",
                title: "Press a key with the real keyboard",
                description:
                    "Presses a key or shortcut with the real keyboard, like `Return`, `Escape`, `cmd+space`, or `cmd+shift+4`. Requires active computer takeover.",
                inputSchema: schema([
                    "key": [
                        "type": "string",
                        "description": "A key name or `modifier+key` combination, like `cmd+s`.",
                    ]
                ], required: ["key"]))
        ) { identity, args in
            try await control.screenPressKey(
                identity: identity, key: try requiredString(args, "key"))
        }

        return server
    }

    // MARK: Argument helpers

    private static func requiredString(_ args: [String: Value], _ key: String) throws -> String {
        guard let value = args[key]?.stringValue, !value.isEmpty else {
            throw ControlError.invalidArgument("`\(key)` is required and must be a non-empty string.")
        }
        return value
    }

    private static func requiredStringArray(_ args: [String: Value], _ key: String) throws -> [String] {
        guard let values = args[key]?.arrayValue, !values.isEmpty,
            let strings = values.compactMap(\.stringValue) as [String]?,
            strings.count == values.count
        else {
            throw ControlError.invalidArgument(
                "`\(key)` is required and must be a non-empty array of strings.")
        }
        return strings
    }

    private static func stringArray(_ args: [String: Value], _ key: String) -> [String] {
        args[key]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func boolArg(_ args: [String: Value], _ key: String, default defaultValue: Bool) -> Bool {
        args[key]?.boolValue ?? defaultValue
    }

    private static func doubleArg(
        _ args: [String: Value], _ key: String, default defaultValue: Double? = nil
    ) throws -> Double {
        if let value = args[key]?.numberValue { return value }
        if let defaultValue { return defaultValue }
        throw ControlError.invalidArgument("`\(key)` is required and must be a number.")
    }

    private static func intArg(_ args: [String: Value], _ key: String, default defaultValue: Int) -> Int {
        if let value = args[key]?.numberValue { return Int(value) }
        return defaultValue
    }

    // MARK: Result helpers

    private static func errorMessage(_ error: Error) -> String {
        if let controlError = error as? ControlError {
            return controlError.errorDescription ?? "\(controlError)"
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private static func summarize(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > 240 ? String(flat.prefix(240)) + "…" : flat
    }
}
