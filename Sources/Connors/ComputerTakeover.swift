import AppKit
import ApplicationServices
import CoreGraphics

struct ScreenActionContext {
    let clientID: String
    let clientName: String
    let overlayID: UUID
    let delay: Double
    let checkpoint: @MainActor () async throws -> Void
}

/// Raw mouse, keyboard, and scroll actions with the real pointer and keyboard. Only
/// usable while the user has approved computer takeover. Every action shows the mock
/// cursor, waits out the action delay, and checks for pause/stop before posting.
@MainActor
final class ComputerTakeover {
    private let overlay: ActionOverlay

    init(overlay: ActionOverlay) {
        self.overlay = overlay
    }

    func move(x: Double, y: Double, context: ScreenActionContext) async throws -> String {
        let point = CGPoint(x: x, y: y)
        return try await withOverlay(context) {
            try await prepare(
                label: "Move to (\(Int(x)), \(Int(y)))", point: point, context: context)
            InputEvents.moveMouse(to: point, global: true)
            return "Moved the pointer to (\(Int(x)), \(Int(y)))."
        }
    }

    func click(
        x: Double, y: Double, button: String?, double: Bool, modifiers: [String],
        context: ScreenActionContext
    ) async throws -> String {
        let point = CGPoint(x: x, y: y)
        let flags = try InputEvents.flags(from: modifiers)
        let isRight = button == "right"
        let mouseButton: InputEvents.MouseButton = isRight ? .right : .left
        let verb = isRight ? "Right-click" : double ? "Double-click" : "Click"
        return try await withOverlay(context) {
            try await prepare(
                label: "\(verb) (\(Int(x)), \(Int(y)))", point: point, context: context)
            try await InputEvents.click(
                at: point, button: mouseButton, count: double ? 2 : 1, flags: flags, global: true)
            return "\(verb)ed at (\(Int(x)), \(Int(y))) with the real mouse."
        }
    }

    func drag(
        fromX: Double, fromY: Double, toX: Double, toY: Double, modifiers: [String],
        context: ScreenActionContext
    ) async throws -> String {
        let start = CGPoint(x: fromX, y: fromY)
        let end = CGPoint(x: toX, y: toY)
        let flags = try InputEvents.flags(from: modifiers)
        return try await withOverlay(context) {
            try await prepare(
                label: "Drag (\(Int(fromX)), \(Int(fromY))) → (\(Int(toX)), \(Int(toY)))",
                point: start, context: context)
            InputEvents.mouse(
                .mouseMoved, at: start, button: .left, flags: flags, global: true)
            try await Task.sleep(for: .milliseconds(30))
            InputEvents.mouse(
                .leftMouseDown, at: start, button: .left, flags: flags, global: true)
            var current = start
            defer {
                InputEvents.mouse(
                    .leftMouseUp, at: current, button: .left, flags: flags, global: true)
            }
            let distance = hypot(end.x - start.x, end.y - start.y)
            let steps = min(max(Int(distance / 25), 4), 40)
            for step in 1...steps {
                try await context.checkpoint()
                let t = Double(step) / Double(steps)
                current = CGPoint(
                    x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                InputEvents.mouse(
                    .leftMouseDragged, at: current, button: .left, flags: flags, global: true)
                try await Task.sleep(for: .milliseconds(12))
            }
            try await Task.sleep(for: .milliseconds(80))
            return "Dragged from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY))) with the real mouse."
        }
    }

    func scroll(
        x: Double?, y: Double?, direction: String, amount: Int, context: ScreenActionContext
    ) async throws -> String {
        let directions = ["up": (1, 0), "down": (-1, 0), "left": (0, 1), "right": (0, -1)]
        guard let (vertical, horizontal) = directions[direction] else {
            throw ControlError.invalidArgument(
                "`direction` must be up, down, left or right.")
        }
        let lines = Int32(min(max(amount, 1), 200))
        let point: CGPoint
        if let x, let y {
            point = CGPoint(x: x, y: y)
        } else {
            point = CGEvent(source: nil)?.location ?? .zero
        }
        let whereText = x != nil && y != nil ? " at (\(Int(point.x)), \(Int(point.y)))" : ""
        return try await withOverlay(context) {
            try await prepare(
                label: "Scroll \(direction)\(whereText)", point: point, context: context)
            try InputEvents.scroll(
                at: point, vertical: Int32(vertical) * lines, horizontal: Int32(horizontal) * lines,
                global: true)
            return "Scrolled \(direction) by \(lines) lines\(whereText)."
        }
    }

    func typeText(text: String, context: ScreenActionContext) async throws -> String {
        guard !text.isEmpty else {
            throw ControlError.invalidArgument("`text` is missing or empty.")
        }
        let point = CGEvent(source: nil)?.location ?? .zero
        return try await withOverlay(context) {
            try await prepare(
                label: "Type \"\(Self.clip(text, 32))\"", point: point, context: context)
            await InputEvents.postText(text, global: true)
            return "Typed \(text.count) characters with the real keyboard."
        }
    }

    func pressKey(spec: String, context: ScreenActionContext) async throws -> String {
        guard !spec.isEmpty else {
            throw ControlError.invalidArgument("`key` is missing.")
        }
        let (code, flags) = try InputEvents.parseKey(spec)
        let point = CGEvent(source: nil)?.location ?? .zero
        return try await withOverlay(context) {
            try await prepare(label: "Press \(spec)", point: point, context: context)
            InputEvents.pressKey(code, flags: flags, global: true)
            return "Pressed \(spec) with the real keyboard."
        }
    }

    // MARK: Helpers

    private func prepare(label: String, point: CGPoint, context: ScreenActionContext) async throws {
        let anchor = CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        await overlay.show(
            chat: context.overlayID, name: context.clientName, label: label, frame: nil,
            fallback: anchor, window: nil, pid: nil)
        try await context.checkpoint()
        if context.delay > 0 {
            try await Task.sleep(for: .seconds(context.delay))
        }
        try await context.checkpoint()
    }

    private func withOverlay<T>(
        _ context: ScreenActionContext, _ body: () async throws -> T
    ) async throws -> T {
        do {
            let result = try await body()
            overlay.finish(chat: context.overlayID, after: .milliseconds(900))
            return result
        } catch {
            overlay.hideGhost(chat: context.overlayID)
            throw error
        }
    }

    private static func clip(_ text: String, _ length: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > length ? String(flat.prefix(length)) + "…" : flat
    }
}
