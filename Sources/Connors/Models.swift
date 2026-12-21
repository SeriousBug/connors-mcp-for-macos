import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - App identity

enum AppInfo {
    static let displayName = "Connor's MCP for MacOS"
    static let shortName = "Connor's MCP"
    /// Server name shown to MCP clients and agents.
    static let mcpServerName = "cmm-computer-use"
    static let version = "0.1.1"
    static let websiteURL = "https://github.com/SeriousBug/connors-mcp-for-macos"
}

// MARK: - Server state

enum ServerStatus: Equatable {
    case stopped
    case starting
    case running(port: Int)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var port: Int? {
        if case .running(let port) = self { return port }
        return nil
    }

    var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running(let port): return "Running on 127.0.0.1:\(port)"
        case .failed(let message): return "Failed: \(message)"
        }
    }
}

// MARK: - Permissions

enum ComputerPermission: String, CaseIterable, Identifiable, Sendable {
    case accessibility
    case screenRecording
    case inputMonitoring

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        case .inputMonitoring: return "Input Monitoring"
        }
    }

    var detail: String {
        switch self {
        case .accessibility:
            return "Reads app windows and sends clicks, text, and key presses to approved apps."
        case .screenRecording:
            return "Takes screenshots of approved apps and your screen during computer use."
        case .inputMonitoring:
            return "Notices when you use your mouse or keyboard during takeover, and listens for your stop-all-control shortcut."
        }
    }

    var icon: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .inputMonitoring: return "keyboard"
        }
    }

    var pane: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .screenRecording: return "Privacy_ScreenCapture"
        case .inputMonitoring: return "Privacy_ListenEvent"
        }
    }

    var isGranted: Bool {
        switch self {
        case .accessibility: return AXIsProcessTrusted()
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        case .inputMonitoring: return CGPreflightListenEventAccess()
        }
    }
}

struct PermissionSnapshot: Equatable, Sendable {
    var accessibility = false
    var screenRecording = false
    var inputMonitoring = false

    var allGranted: Bool { accessibility && screenRecording && inputMonitoring }

    func isGranted(_ permission: ComputerPermission) -> Bool {
        switch permission {
        case .accessibility: return accessibility
        case .screenRecording: return screenRecording
        case .inputMonitoring: return inputMonitoring
        }
    }

    var missing: [ComputerPermission] {
        ComputerPermission.allCases.filter { !isGranted($0) }
    }

    static func current() -> PermissionSnapshot {
        PermissionSnapshot(
            accessibility: AXIsProcessTrusted(),
            screenRecording: CGPreflightScreenCaptureAccess(),
            inputMonitoring: CGPreflightListenEventAccess())
    }
}

// MARK: - Grants & takeover

struct AppGrant: Identifiable, Equatable, Sendable {
    let clientID: String
    let clientName: String
    let bundleID: String
    let appName: String
    let grantedAt: Date
    var lastUsedAt: Date

    var id: String { "\(clientID)|\(bundleID)" }
    var key: String { id }

    func isExpired(at now: Date = Date(), timeout: AppAccessTimeout) -> Bool {
        guard let duration = timeout.duration else { return false }
        return now.timeIntervalSince(lastUsedAt) >= duration
    }
}

/// How long an app access grant survives without being used. `unlimited`
/// keeps the current behavior: grants last until the app quits, the server
/// stops, the client disconnects, or the user revokes them.
enum AppAccessTimeout: Int, CaseIterable, Identifiable, Sendable {
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case oneHour = 3600
    case fourHours = 14400
    case twelveHours = 43200
    case twentyFourHours = 86400
    case unlimited = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .fiveMinutes: return "5 minutes"
        case .fifteenMinutes: return "15 minutes"
        case .thirtyMinutes: return "30 minutes"
        case .oneHour: return "1 hour"
        case .fourHours: return "4 hours"
        case .twelveHours: return "12 hours"
        case .twentyFourHours: return "24 hours"
        case .unlimited: return "Unlimited"
        }
    }

    var duration: TimeInterval? {
        self == .unlimited ? nil : TimeInterval(rawValue)
    }

    static let defaultValue: AppAccessTimeout = .oneHour
}

enum TakeoverState: Equatable, Sendable {
    case idle
    case awaitingConsent(clientID: String, clientName: String, reason: String)
    case active(clientID: String, clientName: String, since: Date)
    case paused(clientID: String, clientName: String, reason: String, since: Date)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    var isEngaged: Bool { isActive || isPaused }

    var clientID: String? {
        switch self {
        case .idle: return nil
        case .awaitingConsent(let id, _, _), .active(let id, _, _), .paused(let id, _, _, _): return id
        }
    }

    var clientName: String? {
        switch self {
        case .idle: return nil
        case .awaitingConsent(_, let name, _), .active(_, let name, _), .paused(_, let name, _, _): return name
        }
    }

    var summary: String {
        switch self {
        case .idle:
            return "No computer takeover"
        case .awaitingConsent(_, let name, _):
            return "Waiting for you to allow “\(name)” to take over"
        case .active(_, let name, let since):
            return "“\(name)” is controlling your Mac since \(since.formatted(date: .omitted, time: .shortened))"
        case .paused(_, let name, let reason, _):
            return "“\(name)” is paused because you \(reason)"
        }
    }
}

struct TakeoverRuntime {
    var clientID: String
    var clientName: String
    var startedAt: Date
    var savedCursor: CGPoint?
    var phase: TakeoverState
}

// MARK: - Activity

enum ActivityOutcome: Equatable, Sendable {
    case ok
    case denied
    case error
    case info
}

struct ActivityEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let date: Date
    let clientName: String
    let tool: String
    let appName: String?
    let summary: String
    let outcome: ActivityOutcome
}

// MARK: - Overlay prompts

struct AppConsentPrompt {
    let id: UUID
    let clientName: String
    let appName: String
    let bundleID: String
    let icon: NSImage?
    /// App window frames in Accessibility / CG coordinates (top-left origin of the main display).
    let windowFrames: [CGRect]
    let sensitive: Bool
    let actionHint: String?
}

struct TakeoverConsentPrompt {
    let id: UUID
    let clientName: String
    let reason: String
    let stopShortcut: String
}

struct PausePrompt {
    let id: UUID
    let clientName: String
    let reason: String
    let stopShortcut: String
}

enum PauseDecision {
    case keepGoing
    case stop
}

// MARK: - Settings keys

enum SettingsKey {
    static let port = "connors.port"
    static let portDefaultMigration = "connors.portDefaultMigration"
    static let actionDelay = "connors.actionDelay"
    static let emergencyShortcut = "connors.emergencyShortcut"
    static let welcomeIntroSeen = "connors.welcomeIntroSeen"
    static let disabledRedactionCategories = "connors.redaction.disabledCategories"
    static let customRedactionRules = "connors.redaction.customRules"
    static let appAccessTimeout = "connors.appAccessTimeout"

    /// The old default, migrated to `defaultPort` once so existing installs move off the
    /// round port that other software tends to use.
    static let legacyDefaultPort = 8765
    static let defaultPort = 11891
    static let defaultActionDelay = 0.3
    static let minimumActionDelay = 0.1
    static let maximumActionDelay = 2.0
}

// MARK: - Errors

enum ControlError: LocalizedError {
    case emergencyStopped
    case serverStopped
    case missingPermission(ComputerPermission, purpose: String)
    case appNotFound(String)
    case ambiguousApp(String, String)
    case deniedApp(String)
    case deniedTakeover
    case takeoverRequired(String)
    case takeoverStopped
    case noActiveTakeover
    case busy(String)
    case invalidArgument(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .emergencyStopped:
            return "Computer control is cut off after an emergency stop. The user must resume computer control in \(AppInfo.displayName) before an agent can control apps again."
        case .serverStopped:
            return "The MCP server is stopped. Ask the user to start it in \(AppInfo.displayName)."
        case .missingPermission(let permission, let purpose):
            return "\(AppInfo.displayName) needs the \(permission.title) permission to \(purpose). Ask the user to grant it on the \(AppInfo.displayName) dashboard."
        case .appNotFound(let query):
            return "No running app matches `\(query)`. Call `list_apps` to see the running apps."
        case .ambiguousApp(let query, let options):
            return "More than one app is called `\(query)`. Use `pid <n>` instead: \(options)"
        case .deniedApp(let name):
            return "The user did not allow this client to control \(name)."
        case .deniedTakeover:
            return "The user did not allow computer takeover (control of the real mouse and keyboard)."
        case .takeoverRequired(let hint):
            return "This needs computer takeover (control of the real mouse and keyboard). Call `start_computer_use` first; the user will be asked to approve it. \(hint)"
        case .takeoverStopped:
            return "The user stopped computer takeover. Check with the user before asking to take over again."
        case .noActiveTakeover:
            return "Computer takeover is not active. Call `start_computer_use` first; the user will be asked to approve it."
        case .busy(let message):
            return message
        case .invalidArgument(let message):
            return message
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Sensitive apps

enum ControlPolicy {
    /// Apps that run code, change what other apps may do, or hold secrets.
    static let sensitive: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "com.apple.systempreferences",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
    ]
}
