import AppKit
import ApplicationServices
import CoreGraphics

enum Permissions {
    static func snapshot() -> PermissionSnapshot {
        PermissionSnapshot.current()
    }

    /// Makes macOS list Connors in the permission's pane, shows its own prompt
    /// the first time, then opens the pane.
    @MainActor
    static func request(_ permission: ComputerPermission) {
        switch permission {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(
                ["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        }
        openPane(permission)
    }

    @MainActor
    static func openPane(_ permission: ComputerPermission) {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(permission.pane)")
        {
            NSWorkspace.shared.open(url)
        }
    }
}
