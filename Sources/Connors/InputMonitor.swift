import CoreGraphics
import Foundation

/// Notices the user's own mouse and keyboard input. It listens only, and ignores synthetic
/// events that Connors posts (tagged with `InputEvents.eventTag`). It also watches for the
/// configurable stop-all-control shortcut (Command-Esc by default) to trigger an emergency stop.
///
/// Adapted from Mersu's InputWatcher, extended with the stop shortcut.
@MainActor
final class InputMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var shortcut: EmergencyShortcut
    private var lastMouseLocation: CGPoint?

    private let onUserInput: @MainActor (String) -> Void
    private let onEmergencyStop: @MainActor () -> Void

    init(
        shortcut: EmergencyShortcut = .defaultShortcut,
        onUserInput: @escaping @MainActor (String) -> Void,
        onEmergencyStop: @escaping @MainActor () -> Void
    ) {
        self.shortcut = shortcut
        self.onUserInput = onUserInput
        self.onEmergencyStop = onEmergencyStop
    }

    var isRunning: Bool { tap != nil }

    func updateShortcut(_ shortcut: EmergencyShortcut) {
        self.shortcut = shortcut
    }

    /// Starts listening. Returns false when macOS does not let Connors listen yet
    /// (the Input Monitoring permission is missing).
    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown,
            .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<InputMonitor>.fromOpaque(info).takeUnretainedValue()
            // macOS turns a tap off that is too slow, or when the user is typing a secure input.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                MainActor.assumeIsolated { monitor.reenable() }
            } else if event.getIntegerValueField(.eventSourceUserData) != InputEvents.eventTag {
                MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
            }
            return Unmanaged.passUnretained(event)
        }
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: mask, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
    }

    private func reenable() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .keyDown:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let repeatEvent = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !repeatEvent, shortcut.matches(keyCode: code, flags: event.flags) {
                onEmergencyStop()
                return
            }
            onUserInput("pressed a key")

        case .keyUp:
            break

        case .flagsChanged:
            onUserInput("pressed a modifier key")

        case .mouseMoved:
            let location = event.location
            if let last = lastMouseLocation {
                let distance = hypot(location.x - last.x, location.y - last.y)
                if distance >= 1 { onUserInput("moved the mouse") }
            }
            lastMouseLocation = location

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            lastMouseLocation = event.location
            onUserInput("clicked the mouse")

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            lastMouseLocation = event.location
            onUserInput("dragged the mouse")

        case .scrollWheel:
            lastMouseLocation = event.location
            onUserInput("scrolled")

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            lastMouseLocation = event.location

        default:
            break
        }
    }
}
