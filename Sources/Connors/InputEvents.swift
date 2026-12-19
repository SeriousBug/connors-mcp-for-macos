import AppKit
import ApplicationServices
import CoreGraphics

/// Mouse and keyboard event construction, shared by app-directed actions and full
/// computer takeover. Every synthetic event carries `eventTag` in
/// `eventSourceUserData`, so our input monitor can tell it apart from the user's input.
enum InputEvents {
    /// "CNNR" — marks events Connors posts.
    static let eventTag: Int64 = 0x434E_4E52

    enum MouseButton {
        case left
        case right

        var cgButton: CGMouseButton { self == .left ? .left : .right }
        var downType: CGEventType { self == .left ? .leftMouseDown : .rightMouseDown }
        var upType: CGEventType { self == .left ? .leftMouseUp : .rightMouseUp }
        var draggedType: CGEventType { self == .left ? .leftMouseDragged : .rightMouseDragged }
    }

    static let modifierKeys: [String: (CGKeyCode, CGEventFlags)] = [
        "cmd": (55, .maskCommand), "shift": (56, .maskShift), "option": (58, .maskAlternate),
        "ctrl": (59, .maskControl),
    ]

    static let modifierAliases = [
        "command": "cmd", "super": "cmd", "meta": "cmd", "alt": "option", "opt": "option",
        "control": "ctrl",
    ]

    static let aliases = [
        "enter": "return", "esc": "escape", "backspace": "delete", "del": "delete",
        "pgup": "pageup", "pgdn": "pagedown", "arrowup": "up", "arrowdown": "down",
        "arrowleft": "left", "arrowright": "right",
    ]

    static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "`": 50,
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    static let printable: Set<CGKeyCode> = Set(
        "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`".compactMap { keyCodes[String($0)] }
            + [keyCodes["space"]!])

    static func parseKey(_ spec: String) throws -> (CGKeyCode, CGEventFlags) {
        var flags: CGEventFlags = []
        var parts = spec.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard let key = parts.popLast(), !key.isEmpty else {
            throw ControlError.invalidArgument("`\(spec)` is not a key.")
        }
        for modifier in parts {
            switch modifier {
            case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                throw ControlError.invalidArgument(
                    "`\(modifier)` is not a modifier. Use cmd, shift, option or ctrl.")
            }
        }
        guard let code = keyCodes[key] ?? keyCodes[aliases[key] ?? ""] else {
            throw ControlError.invalidArgument(
                "`\(key)` is not a key name the tool knows. Use letters, digits, arrows, return, tab, space, escape, delete, home, end, pageup, pagedown or f1-f12."
            )
        }
        return (code, flags)
    }

    static func flags(from modifiers: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in modifiers {
            let name = modifierAliases[raw.lowercased()] ?? raw.lowercased()
            guard let (_, flag) = modifierKeys[name] else {
                throw ControlError.invalidArgument(
                    "`\(raw)` is not a modifier. Use cmd, shift, option or ctrl.")
            }
            flags.insert(flag)
        }
        return flags
    }

    static func send(
        _ event: CGEvent, pid: pid_t? = nil, global: Bool, window: SkyLight.Window? = nil
    ) {
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        if global {
            event.post(tap: .cghidEventTap)
        } else if let pid {
            if let window { SkyLight.address(event, to: window) }
            event.postToPid(pid)
        }
    }

    static func eventSource(global: Bool) -> CGEventSource? {
        CGEventSource(stateID: global ? .hidSystemState : .privateState)
    }

    static func mouse(
        _ type: CGEventType, at point: CGPoint, button: MouseButton, flags: CGEventFlags,
        global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil, clickState: Int64 = 1
    ) {
        guard
            let event = CGEvent(
                mouseEventSource: eventSource(global: global), mouseType: type,
                mouseCursorPosition: point, mouseButton: button.cgButton)
        else { return }
        event.flags = flags
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        send(event, pid: pid, global: global, window: window)
    }

    static func click(
        at point: CGPoint, button: MouseButton, count: Int, flags: CGEventFlags = [],
        global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil
    ) async throws {
        let source = eventSource(global: global)
        if let move = CGEvent(
            mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point,
            mouseButton: button.cgButton)
        {
            move.flags = flags
            send(move, pid: pid, global: global, window: window)
        }
        try await Task.sleep(for: .milliseconds(30))
        for click in 1...max(1, count) {
            for type in [button.downType, button.upType] {
                guard
                    let event = CGEvent(
                        mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                        mouseButton: button.cgButton)
                else { continue }
                event.setIntegerValueField(.mouseEventClickState, value: Int64(click))
                event.flags = flags
                send(event, pid: pid, global: global, window: window)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    static func moveMouse(to point: CGPoint, flags: CGEventFlags = [], global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil) {
        guard
            let event = CGEvent(
                mouseEventSource: eventSource(global: global), mouseType: .mouseMoved,
                mouseCursorPosition: point, mouseButton: .left)
        else { return }
        event.flags = flags
        send(event, pid: pid, global: global, window: window)
    }

    static func postKey(
        _ code: CGKeyCode, down: Bool, flagsChanged: Bool = false, flags: CGEventFlags = [],
        global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil
    ) {
        guard
            let event = CGEvent(
                keyboardEventSource: eventSource(global: global), virtualKey: code, keyDown: down)
        else { return }
        if flagsChanged { event.type = .flagsChanged }
        event.flags = flags
        send(event, pid: pid, global: global, window: window)
    }

    static func pressKey(
        _ code: CGKeyCode, flags: CGEventFlags = [], global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil
    ) {
        postKey(code, down: true, flags: flags, global: global, pid: pid, window: window)
        postKey(code, down: false, flags: flags, global: global, pid: pid, window: window)
    }

    /// Types text as Unicode keyboard events in small chunks. Used for the global route;
    /// app-directed typing uses Mersu's AX/pid route in `ComputerActions`.
    static func postText(
        _ text: String, global: Bool, pid: pid_t? = nil, window: SkyLight.Window? = nil,
        interChunkDelay: Duration? = nil
    ) async {
        let source = eventSource(global: global)
        let units = Array(text.utf16)
        // An event holds a few characters at most.
        for start in stride(from: 0, to: units.count, by: 16) {
            let chunk = Array(units[start..<min(start + 16, units.count)])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                send(event, pid: pid, global: global, window: window)
            }
            if let interChunkDelay {
                try? await Task.sleep(for: interChunkDelay)
            }
        }
    }

    static func scroll(
        at point: CGPoint, vertical: Int32, horizontal: Int32, global: Bool,
        pid: pid_t? = nil, window: SkyLight.Window? = nil
    ) throws {
        guard
            let event = CGEvent(
                scrollWheelEvent2Source: eventSource(global: global), units: .line, wheelCount: 2,
                wheel1: vertical, wheel2: horizontal, wheel3: 0)
        else {
            throw ControlError.failed("Could not create the scroll event.")
        }
        event.location = point
        send(event, pid: pid, global: global, window: window)
    }
}
