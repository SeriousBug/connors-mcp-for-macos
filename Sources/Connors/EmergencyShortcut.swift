import AppKit
import CoreGraphics
import SwiftUI

/// A global keyboard shortcut that immediately cuts off all computer control.
struct EmergencyShortcut: Codable, Equatable, Sendable {
    var keyCode: UInt16
    var modifiersRawValue: UInt64

    static let relevantModifiers: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift,
    ]

    /// Command-Esc, the default stop-all-control shortcut.
    static let defaultShortcut = EmergencyShortcut(keyCode: 53, modifiers: [.maskCommand])

    init(keyCode: UInt16, modifiers: CGEventFlags) {
        self.keyCode = keyCode
        self.modifiersRawValue = modifiers.intersection(Self.relevantModifiers).rawValue
    }

    var modifiers: CGEventFlags {
        CGEventFlags(rawValue: modifiersRawValue).intersection(Self.relevantModifiers)
    }

    func matches(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        keyCode == self.keyCode
            && flags.intersection(Self.relevantModifiers) == modifiers
    }

    /// Whether a key without modifiers is reasonable as a global shortcut: function keys
    /// don't get typed into text fields, so they can be used on their own.
    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
            .contains(keyCode)
    }

    /// Converts AppKit's modifier flags to the Core Graphics flags the event tap sees.
    static func cgFlags(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.shift) { result.insert(.maskShift) }
        return result
    }

    var displayString: String {
        var text = ""
        if modifiers.contains(.maskControl) { text += "⌃" }
        if modifiers.contains(.maskAlternate) { text += "⌥" }
        if modifiers.contains(.maskShift) { text += "⇧" }
        if modifiers.contains(.maskCommand) { text += "⌘" }
        return text + Self.keyName(for: keyCode)
    }

    private static func keyName(for keyCode: UInt16) -> String {
        keyNames[keyCode] ?? "Key \(keyCode)"
    }

    private static let keyNames: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
        45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫", 53: "Esc",
        64: "F17", 65: "Keypad .", 67: "Keypad *", 69: "Keypad +", 71: "Clear",
        75: "Keypad /", 76: "Keypad ↩", 78: "Keypad -", 79: "F18", 80: "F19", 81: "Keypad =",
        82: "Keypad 0", 83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3", 86: "Keypad 4",
        87: "Keypad 5", 88: "Keypad 6", 89: "Keypad 7", 90: "F20", 91: "Keypad 8",
        92: "Keypad 9", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 105: "F13", 106: "F16", 107: "F14", 109: "F10", 111: "F12", 113: "F15",
        114: "Help", 115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2",
        121: "⇟", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
    ]
}

/// A click-to-record shortcut field. Clicking it starts listening for the next key
/// combination; bare Esc cancels recording. A modifier is required unless the key is a
/// function key, so an ordinary typing key can't accidentally stop all control.
struct ShortcutRecorderView: View {
    let shortcut: EmergencyShortcut
    let onRecord: (EmergencyShortcut) -> Void

    @State private var isRecording = false
    @State private var hint: String?
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isRecording ? "record.circle" : "keyboard")
                        .font(.system(size: 12, weight: .medium))
                    Text(isRecording ? "Press shortcut…" : shortcut.displayString)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(isRecording ? Color.accentColor : Color.primary)
                .frame(width: 152)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isRecording ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isRecording ? Color.accentColor : Color.secondary.opacity(0.35),
                            lineWidth: isRecording ? 1.5 : 1)
                )
            }
            .buttonStyle(.plain)
            .help("Click, then press the key combination you want to use")

            if isRecording {
                Text(hint ?? "Press a key combination. Esc cancels.")
                    .font(.caption2)
                    .foregroundStyle(hint == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if shortcut != .defaultShortcut {
                Button("Reset to \(EmergencyShortcut.defaultShortcut.displayString)") {
                    onRecord(.defaultShortcut)
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
        .onDisappear { stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if isRecording { stopRecording() }
        }
    }

    private func startRecording() {
        hint = nil
        stopMonitor()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handle(event)
        }
    }

    private func stopRecording() {
        isRecording = false
        hint = nil
        stopMonitor()
    }

    private func stopMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecording else { return event }
        let flags = EmergencyShortcut.cgFlags(from: event.modifierFlags)
        let keyCode = UInt16(event.keyCode)
        if keyCode == 53 && flags.isEmpty {
            stopRecording()
            return nil
        }
        guard !flags.isEmpty || EmergencyShortcut.isFunctionKey(keyCode) else {
            hint = "Include a modifier key (⌘, ⌥, ⌃, or ⇧). Esc cancels."
            return nil
        }
        let recorded = EmergencyShortcut(keyCode: keyCode, modifiers: flags)
        stopRecording()
        onRecord(recorded)
        return nil
    }
}
