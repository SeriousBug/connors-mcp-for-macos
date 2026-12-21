import AppKit
import ApplicationServices
import CoreGraphics

/// Context for an app-directed action. The action is gated and consented by
/// `ControlCenter`; the context carries what it needs to show the overlay and wait.
struct AppActionContext {
    let app: NSRunningApplication
    let bundleID: String
    let appName: String
    let clientID: String
    let clientName: String
    let overlayID: UUID
    let delay: Double
    let refs: [String: AXUIElement]
    let checkpoint: @MainActor () async throws -> Void
}

/// Clicks, types, presses, scrolls, hovers, drags and chooses menu items in apps the
/// user approved. Adapted from Mersu's ComputerActions, with Connors' pause/stop
/// checkpoints and overlay.
@MainActor
final class ComputerActions {
    static let systemUI: Set<String> = [
        "com.apple.dock", "com.apple.controlcenter", "com.apple.systemuiserver",
        "com.apple.notificationcenterui", "com.apple.Spotlight", "com.apple.loginwindow",
        "com.apple.UserNotificationCenter",
    ]

    private let overlay: ActionOverlay

    init(overlay: ActionOverlay) {
        self.overlay = overlay
    }

    private enum Route {
        case accessibility
        case events
        case global
    }

    private struct Identity {
        var role: String
        var label: String?
        var frame: CGRect?

        func matches(_ other: Identity, checksFrame: Bool) -> Bool {
            guard role == other.role, label == other.label else { return false }
            guard checksFrame else { return true }
            switch (frame, other.frame) {
            case let (a?, b?):
                return abs(a.minX - b.minX) <= 3 && abs(a.minY - b.minY) <= 3
                    && abs(a.width - b.width) <= 3 && abs(a.height - b.height) <= 3
            case (nil, nil):
                return true
            default:
                return false
            }
        }
    }

    // MARK: Entry points

    func click(
        ref: String, button: String?, double: Bool, modifiers: [String], global: Bool,
        context: AppActionContext
    ) async throws -> String {
        try await withOverlay(context) {
            let element = try target(ref, refs: context.refs)
            let before = try identity(of: element)
            let name = before.label ?? Self.words(before.role)
            let right = button == "right"
            let doubleClick = double
            let actions = Self.actionNames(element)
            let wantsAction = right ? "AXShowMenu" : "AXPress"
            let flags = try InputEvents.flags(from: modifiers)

            var route: Route
            if global {
                route = .global
            } else if !doubleClick, flags.isEmpty, actions.contains(wantsAction) {
                route = .accessibility
            } else if Self.systemUI.contains(context.bundleID) {
                route = .global
            } else {
                route = .events
            }
            if route != .accessibility, before.frame == nil {
                throw ControlError.invalidArgument(
                    "`\(name)` has no position on screen, so it cannot be clicked. Take a new snapshot.")
            }

            let verb = right ? "Right-click" : doubleClick ? "Double-click" : "Click"
            try await announce(
                "\(verb) \"\(Self.clip(name, 40))\"", element: element, before: before,
                context: context, checksFrame: route != .accessibility)

            let frame = try identity(of: element).frame
            if route == .accessibility {
                if AXUIElementPerformAction(element, wantsAction as CFString) == .success {
                    return "\(verb)ed \"\(name)\" with an accessibility action. Take a new snapshot to see the result."
                }
                guard frame != nil else {
                    throw ControlError.failed(
                        "\"\(name)\" did not respond to its accessibility action. Take a new snapshot.")
                }
                route = .events
            }
            guard let frame else {
                throw ControlError.invalidArgument(
                    "`\(name)` has no position on screen. Take a new snapshot.")
            }
            let point = Self.reveal(element, frame: frame)
            let pid = context.app.processIdentifier
            let window = Self.window(of: element, pid: pid)
            let mouseButton: InputEvents.MouseButton = right ? .right : .left
            let count = doubleClick ? 2 : 1

            if route == .global {
                let saved = CGEvent(source: nil)?.location
                try await activate(context, element: element)
                try await context.checkpoint()
                try await InputEvents.click(
                    at: point, button: mouseButton, count: count, flags: flags, global: true)
                if let saved { CGWarpMouseCursorPosition(saved) }
                return "\(verb)ed \"\(name)\" with the real mouse. Take a new snapshot to see the result."
            }

            try await withFocus(context, window: window) {
                try await context.checkpoint()
                try await InputEvents.click(
                    at: point, button: mouseButton, count: count, flags: flags, global: false,
                    pid: pid, window: window)
            }
            return "\(verb)ed \"\(name)\" with mouse events. Take a new snapshot to see the result."
        }
    }

    func typeText(
        text: String, ref: String?, submit: Bool, global: Bool, context: AppActionContext
    ) async throws -> String {
        guard !text.isEmpty else {
            throw ControlError.invalidArgument("`text` is missing or empty.")
        }
        return try await withOverlay(context) {
            let app = AXUIElementCreateApplication(context.app.processIdentifier)
            let element: AXUIElement
            if let ref {
                element = try target(ref, refs: context.refs)
            } else if let focused = AccessibilityTree.element(app, "AXFocusedUIElement") {
                element = focused
            } else {
                throw ControlError.failed(
                    "Nothing in \(context.appName) has keyboard focus. Click a field first, or give a `ref`.")
            }
            let before = try identity(of: element)
            try refuseSecure(element)
            let into = before.label.map { " into \"\(Self.clip($0, 30))\"" } ?? ""
            try await announce(
                "Type \"\(Self.clip(text, 30))\"\(into)", element: element, before: before,
                context: context)
            try refuseSecure(element)

            let pid = context.app.processIdentifier
            if global {
                try await activate(context, element: element)
                try await context.checkpoint()
                await InputEvents.postText(text, global: true)
                if submit {
                    try await Task.sleep(for: .milliseconds(100))
                    try await context.checkpoint()
                    InputEvents.pressKey(
                        InputEvents.keyCodes["return"]!, flags: [], global: true)
                }
                return "Typed \(text.count) characters\(into) with the real keyboard\(submit ? " and pressed Return" : "")."
            }

            var typed = false
            AXUIElementSetAttributeValue(element, "AXFocused" as CFString, kCFBooleanTrue)
            let valueBefore = Self.text(of: element)
            if AXUIElementSetAttributeValue(
                element, "AXSelectedText" as CFString, text as CFString) == .success
            {
                let valueAfter = Self.text(of: element)
                typed =
                    valueBefore == nil
                    || valueAfter.map { $0 != valueBefore && $0.contains(text) } ?? true
            }
            if !typed {
                let window = Self.window(of: element, pid: pid)
                try await withFocus(context, window: window) {
                    try await context.checkpoint()
                    AXUIElementSetAttributeValue(element, "AXFocused" as CFString, kCFBooleanTrue)
                    let valueBefore = Self.text(of: element)
                    await InputEvents.postText(
                        text, global: false, pid: pid, window: window)
                    // Some views only take the keyboard when clicked, like web views that
                    // keep their pages from focusing themselves.
                    if let valueBefore, try await !Self.changes(element, from: valueBefore),
                        let frame = AccessibilityTree.frame(of: element)
                    {
                        try await context.checkpoint()
                        try await InputEvents.click(
                            at: Self.reveal(element, frame: frame), button: .left, count: 1,
                            global: false, pid: pid, window: window)
                        await InputEvents.postText(
                            text, global: false, pid: pid, window: window)
                    }
                    if submit {
                        try await Task.sleep(for: .milliseconds(100))
                        try await context.checkpoint()
                        InputEvents.pressKey(
                            InputEvents.keyCodes["return"]!, flags: [], global: false, pid: pid,
                            window: window)
                    }
                }
            } else if submit {
                try await context.checkpoint()
                InputEvents.pressKey(
                    InputEvents.keyCodes["return"]!, flags: [], global: false, pid: pid)
            }
            let how = typed ? "with accessibility" : "with key events"
            return "Typed \(text.count) characters\(into) \(how)\(submit ? " and pressed Return" : "")."
        }
    }

    func pressKey(spec: String, global: Bool, context: AppActionContext) async throws -> String {
        guard !spec.isEmpty else {
            throw ControlError.invalidArgument("`key` is missing.")
        }
        let (code, typedFlags) = try InputEvents.parseKey(spec)
        return try await withOverlay(context) {
            let app = AXUIElementCreateApplication(context.app.processIdentifier)
            let focused = AccessibilityTree.element(app, "AXFocusedUIElement")
            let plain = !typedFlags.contains(.maskCommand) && !typedFlags.contains(.maskControl)
                && InputEvents.printable.contains(code)
            if plain, let focused, Self.isSecure(focused) {
                throw ControlError.failed(
                    "The focused field is a secure field, and an agent never types into those. Ask the user to fill it in.")
            }
            let useGlobal = global || Self.systemUI.contains(context.bundleID)
            let before = try focused.map(identity)
            try await announce(
                "Press \(spec)", element: focused, before: before, context: context,
                fallback: Self.windowFrame(app))
            if let focused, Self.isSecure(focused), plain {
                throw ControlError.failed(
                    "The focused field is a secure field, and an agent never types into those. Ask the user to fill it in.")
            }
            let pid = context.app.processIdentifier
            if useGlobal {
                try await activate(context, element: focused)
                try await context.checkpoint()
                InputEvents.pressKey(code, flags: typedFlags, global: true)
                return "Pressed \(spec) with the real keyboard. Take a new snapshot to see the result."
            }
            let window = Self.window(of: focused, pid: pid)
            try await withFocus(context, window: window) {
                try await context.checkpoint()
                InputEvents.pressKey(
                    code, flags: typedFlags, global: false, pid: pid, window: window)
            }
            return "Pressed \(spec). Take a new snapshot to see the result."
        }
    }

    func scroll(
        direction: String, amount: Int, ref: String?, context: AppActionContext
    ) async throws -> String {
        let directions = ["up": (1, 0), "down": (-1, 0), "left": (0, 1), "right": (0, -1)]
        guard let (vertical, horizontal) = directions[direction] else {
            throw ControlError.invalidArgument(
                "`direction` must be up, down, left or right.")
        }
        let lines = Int32(min(max(amount, 1), 200))
        return try await withOverlay(context) {
            let app = AXUIElementCreateApplication(context.app.processIdentifier)
            let element: AXUIElement?
            let frame: CGRect?
            if let ref {
                element = try target(ref, refs: context.refs)
                frame = nil
            } else {
                element = nil
                frame = Self.windowFrame(app)
            }
            let before = try element.map(identity)
            try await announce(
                "Scroll \(direction)", element: element, before: before, context: context,
                fallback: frame)
            let elementFrame = try element.map(identity)?.frame
            let elementPoint: CGPoint? = element.flatMap { target in
                elementFrame.map { Self.visibleCenter(of: target, frame: $0) }
            }
            let framePoint = frame.map { CGPoint(x: $0.midX, y: $0.midY) }
            guard let point = elementPoint ?? framePoint else {
                throw ControlError.failed(
                    "There is nothing to scroll in \(context.appName). Take a new snapshot.")
            }
            let pid = context.app.processIdentifier
            let window = Self.window(of: element, pid: pid)
            try await context.checkpoint()
            try InputEvents.scroll(
                at: point, vertical: Int32(vertical) * lines, horizontal: Int32(horizontal) * lines,
                global: false, pid: pid, window: window)
            return "Scrolled \(direction) by \(lines) lines. Take a new snapshot to see the result."
        }
    }

    func hover(ref: String, context: AppActionContext) async throws -> String {
        return try await withOverlay(context) {
            let element = try target(ref, refs: context.refs)
            let before = try identity(of: element)
            guard let frame = before.frame else {
                throw ControlError.invalidArgument(
                    "That element has no position on screen. Take a new snapshot.")
            }
            try await announce(
                "Hover \"\(Self.clip(before.label ?? Self.words(before.role), 40))\"",
                element: element, before: before, context: context)
            let pid = context.app.processIdentifier
            let window = Self.window(of: element, pid: pid)
            try await context.checkpoint()
            InputEvents.moveMouse(
                to: Self.visibleCenter(of: element, frame: frame), global: false, pid: pid,
                window: window)
            return "Moved the pointer over \"\(before.label ?? Self.words(before.role))\". Take a new snapshot to see what appeared."
        }
    }

    func drag(
        fromRef: String, toRef: String, modifiers: [String], context: AppActionContext
    ) async throws -> String {
        let flags = try InputEvents.flags(from: modifiers)
        return try await withOverlay(context) {
            let from = try target(fromRef, refs: context.refs)
            let to = try target(toRef, refs: context.refs)
            let fromIdentity = try identity(of: from)
            let toIdentity = try identity(of: to)
            let fromName = fromIdentity.label ?? Self.words(fromIdentity.role)
            let toName = toIdentity.label ?? Self.words(toIdentity.role)
            guard let fromFrame = fromIdentity.frame, let toFrame = toIdentity.frame else {
                throw ControlError.invalidArgument(
                    "Both elements need a position on screen. Take a new snapshot.")
            }
            let start = Self.reveal(from, frame: fromFrame)
            let end = Self.visibleCenter(of: to, frame: toFrame)
            try await announce(
                "Drag \"\(Self.clip(fromName, 28))\" to \"\(Self.clip(toName, 28))\"",
                element: from, before: fromIdentity, context: context, checksFrame: true)
            // Re-check both ends after the delay.
            _ = try identity(of: to)
            try await context.checkpoint()

            let pid = context.app.processIdentifier
            let window = Self.window(of: from, pid: pid) ?? Self.window(of: nil, pid: pid)
            try await withFocus(context, window: window) {
                try await context.checkpoint()
                InputEvents.mouse(
                    .mouseMoved, at: start, button: .left, flags: flags, global: false, pid: pid,
                    window: window)
                try await Task.sleep(for: .milliseconds(30))
                InputEvents.mouse(
                    .leftMouseDown, at: start, button: .left, flags: flags, global: false, pid: pid,
                    window: window)
                var current = start
                defer {
                    // Always let go of the button, including if the user stops takeover or
                    // the task is cancelled mid-drag.
                    InputEvents.mouse(
                        .leftMouseUp, at: current, button: .left, flags: flags, global: false,
                        pid: pid, window: window)
                }
                let distance = hypot(end.x - start.x, end.y - start.y)
                let steps = min(max(Int(distance / 25), 4), 40)
                for step in 1...steps {
                    try await context.checkpoint()
                    let t = Double(step) / Double(steps)
                    current = CGPoint(
                        x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                    InputEvents.mouse(
                        .leftMouseDragged, at: current, button: .left, flags: flags, global: false,
                        pid: pid, window: window)
                    try await Task.sleep(for: .milliseconds(12))
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            return "Dragged \"\(fromName)\" to \"\(toName)\". Take a new snapshot to see the result."
        }
    }

    func selectMenu(path: [String], context: AppActionContext) async throws -> String {
        guard !path.isEmpty else {
            throw ControlError.invalidArgument(
                "`path` must list the menu titles down to the item, like [\"File\", \"Save\"].")
        }
        return try await withOverlay(context) {
            let app = AXUIElementCreateApplication(context.app.processIdentifier)
            guard var current = AccessibilityTree.element(app, "AXMenuBar") else {
                throw ControlError.failed("\(context.appName) has no menu bar.")
            }
            var bar: AXUIElement?
            for (index, title) in path.enumerated() {
                guard
                    let item = AccessibilityTree.children(current).first(where: {
                        AccessibilityTree.string($0, "AXTitle")?.caseInsensitiveCompare(title)
                            == .orderedSame
                    })
                else {
                    let known = AccessibilityTree.children(current).compactMap {
                        AccessibilityTree.string($0, "AXTitle")
                    }.filter { !$0.isEmpty }
                    throw ControlError.failed(
                        "No menu item \"\(title)\" at level \(index + 1). It has: \(known.joined(separator: ", "))."
                    )
                }
                if index == 0 { bar = item }
                if index == path.count - 1 {
                    if AccessibilityTree.bool(item, "AXEnabled") == false {
                        throw ControlError.failed(
                            "The menu item \"\(path.joined(separator: " > "))\" is disabled.")
                    }
                    let before = try identity(of: item)
                    try await announce(
                        "Choose \(path.joined(separator: " > "))", element: item, before: before,
                        context: context,
                        fallback: bar.flatMap { AccessibilityTree.frame(of: $0) })
                    try await context.checkpoint()
                    guard AXUIElementPerformAction(item, "AXPress" as CFString) == .success else {
                        throw ControlError.failed(
                            "\"\(path.joined(separator: " > "))\" did not respond. Take a snapshot and try the menu bar item."
                        )
                    }
                    return "Chose \(path.joined(separator: " > ")). Take a new snapshot to see the result."
                }
                guard
                    let submenu = AccessibilityTree.children(item).first(where: {
                        AccessibilityTree.string($0, "AXRole") == "AXMenu"
                    })
                else {
                    throw ControlError.failed("\"\(title)\" has no submenu.")
                }
                current = submenu
            }
            throw ControlError.invalidArgument("`path` is empty.")
        }
    }

    // MARK: Overlay + delay

    private func withOverlay<T>(
        _ context: AppActionContext, _ body: () async throws -> T
    ) async throws -> T {
        do {
            let result = try await body()
            overlay.finish(chat: context.overlayID)
            return result
        } catch {
            overlay.hideGhost(chat: context.overlayID)
            throw error
        }
    }

    /// Shows the action, waits so the user can stop it, and checks that the target is
    /// still the element that was shown.
    private func announce(
        _ label: String, element: AXUIElement?, before: Identity?, context: AppActionContext,
        fallback: CGRect? = nil, checksFrame: Bool = false
    ) async throws {
        let pid = context.app.processIdentifier
        let window = element.map(Self.window(of:)) ?? Self.window(of: nil, pid: pid)
        await overlay.show(
            chat: context.overlayID, name: context.clientName, label: label, frame: before?.frame,
            fallback: fallback, window: window, pid: pid)
        try await context.checkpoint()
        if context.delay > 0 {
            try await Task.sleep(for: .seconds(context.delay))
        }
        try await context.checkpoint()
        if let element, let before {
            let after = try identity(of: element)
            guard before.matches(after, checksFrame: checksFrame) else {
                throw ControlError.failed(
                    "The target changed while the user could still stop it. It was \(Self.describe(before)) and is now \(Self.describe(after)). Take a new snapshot and try again."
                )
            }
        }
    }

    // MARK: Element helpers

    private func identity(of element: AXUIElement) throws -> Identity {
        guard let role = AccessibilityTree.string(element, "AXRole") else {
            throw ControlError.failed("The element is gone. Take a new snapshot.")
        }
        return Identity(
            role: role, label: AccessibilityTree.label(of: element),
            frame: AccessibilityTree.frame(of: element))
    }

    private static func describe(_ identity: Identity) -> String {
        var text = words(identity.role)
        if let label = identity.label { text += " \"\(clip(label, 40))\"" }
        if let frame = identity.frame {
            text +=
                " at \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
        }
        return text
    }

    private func target(_ ref: String, refs: [String: AXUIElement]) throws -> AXUIElement {
        guard !ref.isEmpty else { throw ControlError.invalidArgument("`ref` is missing.") }
        guard let element = refs[ref] else {
            throw ControlError.invalidArgument(
                "No element has the ref `\(ref)`. Take a new snapshot; refs last until the next one.")
        }
        return element
    }

    private func refuseSecure(_ element: AXUIElement) throws {
        if Self.isSecure(element) {
            throw ControlError.failed(
                "That is a secure field, and an agent never types into those. Ask the user to fill it in.")
        }
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        AccessibilityTree.string(element, "AXSubrole") == "AXSecureTextField"
            || AccessibilityTree.string(element, "AXRole") == "AXSecureTextField"
    }

    private static func windowFrame(_ app: AXUIElement) -> CGRect? {
        let window =
            AccessibilityTree.element(app, "AXFocusedWindow")
            ?? AccessibilityTree.elements(app, "AXWindows").first
        return window.flatMap { AccessibilityTree.frame(of: $0) }
    }

    private static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    private static func clip(_ text: String, _ length: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > length ? String(flat.prefix(length)) + "…" : flat
    }

    private static func words(_ role: String) -> String {
        var result = ""
        for character in role.dropFirst(2) {
            if character.isUppercase, !result.isEmpty { result += " " }
            result += character.lowercased()
        }
        return result.isEmpty ? role : result
    }

    // MARK: Focus and events

    private func activate(_ context: AppActionContext, element: AXUIElement?) async throws {
        guard !Self.systemUI.contains(context.bundleID) else { return }
        context.app.activate()
        if let element, let window = AccessibilityTree.element(element, "AXWindow") {
            AXUIElementPerformAction(window, "AXRaise" as CFString)
        }
        try await Task.sleep(for: .milliseconds(200))
    }

    private func withFocus<T>(
        _ context: AppActionContext, window: SkyLight.Window?, _ body: () async throws -> T
    ) async throws -> T {
        let pid = context.app.processIdentifier
        guard let window, !Self.isFrontmost(pid), !Self.systemUI.contains(context.bundleID)
        else {
            return try await body()
        }
        SkyLight.focus(pid: pid, window: window.id)
        let result: Result<T, Error>
        do {
            try await Task.sleep(for: .milliseconds(100))
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        // The app handles the events it has before it hears that it is no longer active.
        try? await Task.sleep(for: .milliseconds(200))
        if !Self.isFrontmost(pid) {
            SkyLight.unfocus(pid: pid, window: window.id)
        }
        return try result.get()
    }

    private static func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private static func window(of element: AXUIElement?, pid: pid_t) -> SkyLight.Window? {
        if let element, let window = window(of: element) {
            return window
        }
        let app = AXUIElementCreateApplication(pid)
        let window =
            AccessibilityTree.element(app, "AXFocusedWindow")
            ?? AccessibilityTree.elements(app, "AXWindows").first
        return window.flatMap(SkyLight.window(of:))
    }

    private static func window(of element: AXUIElement) -> SkyLight.Window? {
        // Web content answers `AXWindow` with an element the window server does not know,
        // so the parents come first.
        var ancestor = AccessibilityTree.element(element, "AXParent")
        while let current = ancestor {
            if AccessibilityTree.string(current, "AXRole") == "AXWindow" {
                if let window = SkyLight.window(of: current) { return window }
                break
            }
            ancestor = AccessibilityTree.element(current, "AXParent")
        }
        return AccessibilityTree.element(element, "AXWindow").flatMap(SkyLight.window(of:))
    }

    /// Scrolls the element into view if it is not, and returns the point to click it at.
    private static func reveal(_ element: AXUIElement, frame: CGRect) -> CGPoint {
        AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
        return visibleCenter(of: element, frame: AccessibilityTree.frame(of: element) ?? frame)
    }

    /// The middle of the part of the element that shows.
    private static func visibleCenter(of element: AXUIElement, frame: CGRect) -> CGPoint {
        var visible = frame
        var ancestor = AccessibilityTree.element(element, "AXParent")
        while let current = ancestor {
            let role = AccessibilityTree.string(current, "AXRole")
            if role == "AXScrollArea" || role == "AXWindow",
                let bounds = AccessibilityTree.frame(of: current)
            {
                let clipped = visible.intersection(bounds)
                if !clipped.isEmpty { visible = clipped }
            }
            if role == "AXWindow" { break }
            ancestor = AccessibilityTree.element(current, "AXParent")
        }
        return CGPoint(x: visible.midX, y: visible.midY)
    }

    private static func changes(_ element: AXUIElement, from value: String) async throws -> Bool {
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(50))
            if text(of: element) != value { return true }
        }
        return false
    }

    private static func text(of element: AXUIElement) -> String? {
        AccessibilityTree.attribute(element, "AXValue") as? String
    }
}
