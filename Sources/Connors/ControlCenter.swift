import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import ScreenCaptureKit
import ServiceManagement

struct ClientIdentity: Sendable {
    let clientID: String
    let clientName: String
}

struct ControlResult: Sendable {
    var text: String
    var imageJPEG: Data?
}

private struct AppTarget {
    let bundleID: String
    let appName: String
    let icon: NSImage?
    let windowFrames: [CGRect]
    let windows: [SkyLight.Window]
    let running: NSRunningApplication?
}

/// The single MainActor coordinator for permissions, OAuth UI state, app grants,
/// computer takeover, overlays, activity, and every control operation.
@MainActor
final class ControlCenter: ObservableObject {
    // MARK: Published UI state

    @Published private(set) var serverStatus: ServerStatus = .stopped
    @Published private(set) var permissions = PermissionSnapshot.current()
    @Published private(set) var clients: [ConnectedClientInfo] = []
    @Published private(set) var grants: [AppGrant] = []
    @Published private(set) var takeover: TakeoverState = .idle
    @Published private(set) var emergencyStopped = false
    @Published private(set) var activity: [ActivityEntry] = []
    @Published private(set) var pendingAuthorizations: [PendingAuthorization] = []
    @Published private(set) var actionDelay: Double = SettingsKey.defaultActionDelay
    @Published private(set) var port: Int = SettingsKey.defaultPort
    @Published private(set) var emergencyShortcut: EmergencyShortcut = .defaultShortcut
    @Published private(set) var disabledRedactionCategories: Set<RedactionCategory> = []
    @Published private(set) var customRedactionRulesText: String = ""
    @Published private(set) var customRedactionRulesError: String?
    @Published private(set) var customRedactionRuleCount: Int = 0
    @Published private(set) var appAccessTimeout: AppAccessTimeout = .defaultValue
    @Published private(set) var launchAtLoginEnabled = false
    @Published private(set) var launchAtLoginNeedsApproval = false
    @Published private(set) var launchAtLoginError: String?

    var onNeedsAttention: (() -> Void)?

    /// True when this install has no saved port yet. Only the first launch may
    /// auto-select a free port; later launches must keep the configured port so
    /// existing clients don't silently lose their endpoint.
    let isFirstLaunch: Bool

    // MARK: Infrastructure

    var oauthStore: OAuthStore?
    private var pendingAuthorizers: [String: OAuthStore] = [:]

    private let overlay = ActionOverlay()
    private let interactive = InteractiveOverlayController()
    private let grantHelper = PermissionHelperController()
    private lazy var actions = ComputerActions(overlay: overlay)
    private lazy var screenActions = ComputerTakeover(overlay: overlay)
    private let gate = ActionGate()
    private let accessibilityQueue = DispatchQueue(
        label: "dev.bgenc.connors.accessibility", qos: .userInitiated)

    private var inputMonitor: InputMonitor!

    // MARK: Control state (MainActor only)

    private var refsByClient: [String: [String: AXUIElement]] = [:]
    private var overlayIDs: [String: UUID] = [:]
    private var appConsentInFlight: [String: Task<Bool, Never>] = [:]
    private var takeoverStartedAt: Date?
    private var takeoverOverlayID: UUID?
    private var takeoverSavedCursor: CGPoint?
    private var pauseWaiters: [CheckedContinuation<Bool, Never>] = []
    private var pauseTask: Task<Void, Never>?
    private var pausePromptID: UUID?
    private var suppressInputUntil = Date.distantPast
    private var serverStopped = false

    // MARK: Init

    init() {
        let defaults = UserDefaults.standard
        let savedPort = defaults.integer(forKey: SettingsKey.port)
        isFirstLaunch = savedPort <= 0
        if !defaults.bool(forKey: SettingsKey.portDefaultMigration) {
            if savedPort == SettingsKey.legacyDefaultPort {
                port = SettingsKey.defaultPort
                defaults.set(port, forKey: SettingsKey.port)
            } else {
                port = savedPort > 0 ? savedPort : SettingsKey.defaultPort
            }
            defaults.set(true, forKey: SettingsKey.portDefaultMigration)
        } else {
            port = savedPort > 0 ? savedPort : SettingsKey.defaultPort
        }
        let savedDelay = defaults.double(forKey: SettingsKey.actionDelay)
        actionDelay =
            savedDelay > 0
            ? min(
                max(savedDelay, SettingsKey.minimumActionDelay), SettingsKey.maximumActionDelay)
            : SettingsKey.defaultActionDelay
        if let savedShortcut = defaults.data(forKey: SettingsKey.emergencyShortcut),
            let decoded = try? JSONDecoder().decode(EmergencyShortcut.self, from: savedShortcut)
        {
            emergencyShortcut = decoded
        }
        let disabledRedaction = Set(
            (defaults.stringArray(forKey: SettingsKey.disabledRedactionCategories) ?? [])
                .compactMap(RedactionCategory.init(rawValue:)))
        disabledRedactionCategories = disabledRedaction
        let customRules = defaults.string(forKey: SettingsKey.customRedactionRules) ?? ""
        customRedactionRulesText = customRules
        let applied = RedactionRulesStore.shared.apply(
            disabledCategories: disabledRedaction, customRulesText: customRules)
        customRedactionRulesError = applied.error
        customRedactionRuleCount = applied.customRuleCount
        if let savedTimeout = defaults.object(forKey: SettingsKey.appAccessTimeout) as? Int,
            let timeout = AppAccessTimeout(rawValue: savedTimeout)
        {
            appAccessTimeout = timeout
        }
        refreshLaunchAtLoginStatus()
        overlay.setStopShortcut(emergencyShortcut.displayString)
        inputMonitor = InputMonitor(
            shortcut: emergencyShortcut,
            onUserInput: { [weak self] reason in self?.userInputDetected(reason) },
            onEmergencyStop: { [weak self] in self?.emergencyStop() })
    }

    // MARK: Server & settings lifecycle

    func setServerStatus(_ status: ServerStatus) {
        serverStatus = status
    }

    /// The port the server is actually bound to right now, falling back to the
    /// configured port when the server isn't running.
    var activePort: Int {
        serverStatus.port ?? port
    }

    func updateActionDelay(_ value: Double) {
        let clamped = min(
            max(value, SettingsKey.minimumActionDelay), SettingsKey.maximumActionDelay)
        actionDelay = clamped
        UserDefaults.standard.set(clamped, forKey: SettingsKey.actionDelay)
    }

    func notePortChosen(_ port: Int) {
        self.port = port
        UserDefaults.standard.set(port, forKey: SettingsKey.port)
    }

    func updateEmergencyShortcut(_ shortcut: EmergencyShortcut) {
        emergencyShortcut = shortcut
        inputMonitor.updateShortcut(shortcut)
        overlay.setStopShortcut(shortcut.displayString)
        if let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: SettingsKey.emergencyShortcut)
        }
    }

    // MARK: App access timeout & launch at login

    func setAppAccessTimeout(_ timeout: AppAccessTimeout) {
        appAccessTimeout = timeout
        UserDefaults.standard.set(timeout.rawValue, forKey: SettingsKey.appAccessTimeout)
        expireStaleGrants()
    }

    /// Revokes grants that have not been used within the configured timeout.
    /// Called on every tool use, when the setting changes, and once a second
    /// from the app's refresh timer.
    func expireStaleGrants(now: Date = Date()) {
        let expired = grants.filter { $0.isExpired(at: now, timeout: appAccessTimeout) }
        for grant in expired {
            removeGrant(id: grant.id)
            record(
                clientName: "You", tool: "app_access", appName: grant.appName,
                summary:
                    "Revoked \(grant.clientName)'s access to \(grant.appName) after inactivity",
                outcome: .info)
        }
    }

    func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = status == .enabled || status == .requiresApproval
        launchAtLoginNeedsApproval = status == .requiresApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError =
                "Could not \(enabled ? "enable" : "disable") launch at login: \(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
    }

    // MARK: Redaction settings

    func isRedactionCategoryEnabled(_ category: RedactionCategory) -> Bool {
        !disabledRedactionCategories.contains(category)
    }

    func setRedactionCategory(_ category: RedactionCategory, enabled: Bool) {
        if enabled {
            disabledRedactionCategories.remove(category)
        } else {
            disabledRedactionCategories.insert(category)
        }
        UserDefaults.standard.set(
            disabledRedactionCategories.map(\.rawValue).sorted(),
            forKey: SettingsKey.disabledRedactionCategories)
        applyRedactionConfiguration()
    }

    func updateCustomRedactionRules(_ text: String) {
        customRedactionRulesText = text
        UserDefaults.standard.set(text, forKey: SettingsKey.customRedactionRules)
        applyRedactionConfiguration()
    }

    func resetRedactionSettings() {
        disabledRedactionCategories = []
        customRedactionRulesText = ""
        UserDefaults.standard.removeObject(forKey: SettingsKey.disabledRedactionCategories)
        UserDefaults.standard.removeObject(forKey: SettingsKey.customRedactionRules)
        applyRedactionConfiguration()
    }

    private func applyRedactionConfiguration() {
        let applied = RedactionRulesStore.shared.apply(
            disabledCategories: disabledRedactionCategories, customRulesText: customRedactionRulesText)
        customRedactionRulesError = applied.error
        customRedactionRuleCount = applied.customRuleCount
    }

    func startMonitoring() {
        refreshPermissions()
        _ = inputMonitor.start()
    }

    func refreshPermissions() {
        let current = PermissionSnapshot.current()
        if current != permissions { permissions = current }
        if current.inputMonitoring, !inputMonitor.isRunning {
            _ = inputMonitor.start()
        }
    }

    @MainActor
    func requestPermission(_ permission: ComputerPermission) {
        Permissions.request(permission)
        refreshPermissions()
        grantHelper.show(for: permission) { [weak self] in
            self?.refreshPermissions()
        }
    }

    // MARK: Server stop/start

    /// Clears the stopped cutoff when the user starts or restarts the MCP server.
    func handleServerStarting() {
        serverStopped = false
    }

    /// Cuts off in-flight computer control when the user stops the MCP server.
    func handleServerStopped() {
        serverStopped = true
        pausePromptID = nil
        pauseTask?.cancel()
        pauseTask = nil
        interactive.cancelAll()
        if takeover.isEngaged {
            endTakeover(reason: "server stopped", restoreCursor: true, hideOverlay: true)
        } else {
            let waiters = pauseWaiters
            pauseWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: false) }
        }
        grants.removeAll()
        refsByClient.removeAll()
        overlay.hideEverything()
        record(
            clientName: "You", tool: "server", appName: nil,
            summary: "Stopped the MCP server and ended computer control", outcome: .info)
    }

    func refreshClients() async {
        guard let oauthStore else { return }
        clients = await oauthStore.connectedClients()
    }

    // MARK: OAuth connection approval

    func presentAuthorization(_ request: PendingAuthorization, oauth: OAuthStore) {
        if !pendingAuthorizations.contains(where: { $0.id == request.id }) {
            pendingAuthorizations.append(request)
            pendingAuthorizers[request.id] = oauth
        }
        onNeedsAttention?()
    }

    func resolveAuthorization(id: String, approved: Bool) async {
        guard let oauth = pendingAuthorizers.removeValue(forKey: id) else { return }
        let request = pendingAuthorizations.first { $0.id == id }
        pendingAuthorizations.removeAll { $0.id == id }
        await oauth.resolveAuthorization(id: id, approved: approved)
        if let request {
            record(
                clientName: request.clientName, tool: "oauth_connect", appName: nil,
                summary: approved
                    ? "Approved connection for \(request.clientName)"
                    : "Denied connection for \(request.clientName)",
                outcome: approved ? .ok : .denied)
        }
        await refreshClients()
    }

    func denyAllPendingAuthorizations() async {
        let pending = pendingAuthorizations
        let authorizers = pendingAuthorizers
        pendingAuthorizations.removeAll()
        pendingAuthorizers.removeAll()
        for request in pending {
            if let oauth = authorizers[request.id] {
                await oauth.resolveAuthorization(id: request.id, approved: false)
            }
        }
    }

    func disconnectClient(_ clientID: String) async {
        let name = clients.first(where: { $0.clientID == clientID })?.clientName ?? "Client"
        await oauthStore?.revokeClient(clientID)
        revokeGrants(forClient: clientID)
        if takeover.clientID == clientID {
            endTakeover(reason: "client disconnected", restoreCursor: false, hideOverlay: true)
        }
        record(
            clientName: name, tool: "connections", appName: nil,
            summary: "Disconnected \(name)", outcome: .info)
        await refreshClients()
    }

    func revokeAllConnections() async {
        await oauthStore?.revokeAllClients()
        grants.removeAll()
        refsByClient.removeAll()
        if takeover.isEngaged {
            endTakeover(reason: "connections revoked", restoreCursor: false, hideOverlay: true)
        }
        overlay.hideEverything()
        record(
            clientName: "You", tool: "connections", appName: nil,
            summary: "Disconnected all clients and revoked app access", outcome: .info)
        await refreshClients()
    }

    // MARK: Grants management (UI)

    private func revokeGrants(forClient clientID: String) {
        grants.removeAll { $0.clientID == clientID }
        refsByClient.removeValue(forKey: clientID)
        if takeover.clientID != clientID, let overlayID = overlayIDs[clientID] {
            overlay.hide(chat: overlayID)
        }
    }

    func revokeGrant(id: String) {
        guard let grant = grants.first(where: { $0.id == id }) else { return }
        removeGrant(id: id)
        record(
            clientName: "You", tool: "app_access", appName: grant.appName,
            summary: "Revoked \(grant.clientName)'s access to \(grant.appName)", outcome: .info)
    }

    private func removeGrant(id: String) {
        guard let grant = grants.first(where: { $0.id == id }) else { return }
        grants.removeAll { $0.id == id }
        let remaining = grants.contains { $0.clientID == grant.clientID }
        if !remaining {
            refsByClient.removeValue(forKey: grant.clientID)
            if takeover.clientID != grant.clientID, let overlayID = overlayIDs[grant.clientID] {
                overlay.hide(chat: overlayID)
            }
        }
    }

    func revokeAllGrants() {
        grants.removeAll()
        refsByClient.removeAll()
        if takeover.isEngaged {
            endTakeover(reason: "app access revoked", restoreCursor: false, hideOverlay: true)
        }
        overlay.hideEverything()
        record(
            clientName: "You", tool: "app_access", appName: nil,
            summary: "Revoked all app access", outcome: .info)
    }

    func clearActivity() {
        activity.removeAll()
    }

    /// Called when the app terminates. Stops listening, closes overlays, and wakes any waiters
    /// as stopped/denied.
    func shutdown() {
        inputMonitor.stop()
        grantHelper.close()
        pausePromptID = nil
        pauseTask?.cancel()
        pauseTask = nil
        interactive.cancelAll()
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: false) }
        overlay.hideEverything()
    }

    // MARK: Kill switch

    /// Cuts off all computer control immediately: ends takeover, denies pending
    /// consent prompts, revokes every app grant, and refuses further control until the
    /// user explicitly resumes.
    func emergencyStop() {
        guard !emergencyStopped || takeover.isEngaged || !grants.isEmpty else { return }
        let who = takeover.clientName ?? "You"
        emergencyStopped = true
        pausePromptID = nil
        interactive.cancelAll()
        if takeover.isEngaged {
            endTakeover(reason: "emergency stop", restoreCursor: false, hideOverlay: true)
        } else {
            pauseWaiters.removeAll()
        }
        grants.removeAll()
        refsByClient.removeAll()
        overlay.hideEverything()
        record(
            clientName: who, tool: "kill_switch", appName: nil,
            summary: "Emergency stop cut off all computer control", outcome: .info)
    }

    func resumeAfterEmergencyStop() {
        guard emergencyStopped else { return }
        emergencyStopped = false
        record(
            clientName: "You", tool: "kill_switch", appName: nil,
            summary: "Computer control re-enabled", outcome: .info)
    }

    func stopComputerUseFromUser() {
        guard takeover.isEngaged else { return }
        let who = takeover.clientName ?? "An agent"
        endTakeover(reason: "user stopped", restoreCursor: false, hideOverlay: true)
        record(
            clientName: who, tool: "computer_use", appName: nil,
            summary: "You ended computer takeover", outcome: .info)
    }

    // MARK: Activity

    func record(
        clientName: String, tool: String, appName: String?, summary: String,
        outcome: ActivityOutcome
    ) {
        let entry = ActivityEntry(
            date: Date(), clientName: clientName, tool: tool, appName: appName, summary: summary,
            outcome: outcome)
        activity.insert(entry, at: 0)
        if activity.count > 500 {
            activity.removeLast(activity.count - 500)
        }
    }

    // MARK: Tools - no consent needed

    func listApps(identity: ClientIdentity) -> ControlResult {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier != nil
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let lines = running.sorted {
            displayName(of: $0).localizedCaseInsensitiveCompare(displayName(of: $1))
                == .orderedAscending
        }.map { app in
            let bundleID = app.bundleIdentifier ?? ""
            var line =
                "- \(displayName(of: app)) (\(bundleID)), pid \(app.processIdentifier), "
            let allowed = grants.contains {
                $0.clientID == identity.clientID && $0.bundleID == bundleID
            }
            line += allowed ? "allowed for this client" : "not allowed yet (first use asks the user)"
            if app == frontmost { line += ", in front" }
            return line
        }
        return ControlResult(
            text: lines.isEmpty ? "No apps are running." : lines.joined(separator: "\n"))
    }

    func computerUseStatus(identity: ClientIdentity) -> ControlResult {
        var lines: [String] = []
        if emergencyStopped {
            lines.append(
                "EMERGENCY STOP is active. Computer control is cut off until the user resumes it in \(AppInfo.displayName).")
        }
        switch takeover {
        case .idle:
            lines.append("Computer takeover: not active.")
        case .awaitingConsent(let clientID, let name, let reason):
            lines.append(
                "Computer takeover: waiting for user approval for \(name) (\(clientID == identity.clientID ? "this client" : "another client")) to \(reason)."
            )
        case .active(let clientID, let name, let since):
            lines.append(
                "Computer takeover: ACTIVE for \(name) since \(since.formatted(date: .omitted, time: .shortened))."
                + (clientID == identity.clientID ? "" : " It belongs to another client."))
        case .paused(let clientID, _, let reason, _):
            lines.append(
                "Computer takeover: PAUSED because the user \(reason). Waiting for the user to choose Keep Going or Stop."
                + (clientID == identity.clientID ? "" : " It belongs to another client."))
        }
        lines.append("Action delay: \(String(format: "%.2f", actionDelay)) seconds.")
        lines.append(
            "Pressing \(emergencyShortcut.displayString) cuts off all computer control immediately. The user can also stop from the \(AppInfo.displayName) menu bar item.")
        return ControlResult(text: lines.joined(separator: "\n"))
    }

    func waitTool(seconds: Double) async throws -> ControlResult {
        let clamped = min(max(seconds, 0), 30)
        try await Task.sleep(for: .seconds(clamped))
        return ControlResult(text: "Waited \(clamped.formatted()) seconds.")
    }

    // MARK: Tools - app access

    func appWindows(
        identity: ClientIdentity, query: String, includeAuxiliary: Bool = false
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.screenRecording, purpose: "list an app's windows")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "list \(target.appName)'s windows")
            touchApp(identity: identity, app: app, target: target, label: "Listing windows")
            let windows: [SCWindow]
            do {
                windows = try await WindowCapture.windows(
                    of: app.processIdentifier, includeAuxiliary: includeAuxiliary)
            } catch {
                throw ControlError.failed(
                    "Could not list windows: \(error.localizedDescription)")
            }
            guard !windows.isEmpty else {
                return ControlResult(text: "\(target.appName) has no windows.")
            }
            touchApp(identity: identity, app: app, target: target, label: "Listing windows")
            let text = windows.map { window in
                let frame = window.frame
                var line =
                    "- \"\(window.title ?? "")\", \(Int(frame.width))x\(Int(frame.height)) at \(Int(frame.origin.x)),\(Int(frame.origin.y))"
                if !window.isOnScreen {
                    line += ", not on screen (minimized, hidden, or on another Space)"
                }
                return line
            }.joined(separator: "\n")
            return ControlResult(text: text)
        }
    }

    func appState(identity: ClientIdentity, query: String) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "read an app's accessibility tree")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "read \(target.appName)'s accessibility tree")
            touchApp(
                identity: identity, app: app, target: target, label: "Reading accessibility tree")
            let pid = app.processIdentifier
            let name = target.appName
            let bundleID = target.bundleID
            let tree = await withCheckedContinuation {
                (continuation: CheckedContinuation<AccessibilityTree, Never>) in
                accessibilityQueue.async {
                    continuation.resume(
                        returning: AccessibilityTree.snapshot(
                            pid: pid, name: name, bundleID: bundleID))
                }
            }
            refsByClient[identity.clientID] = tree.refs
            touchApp(
                identity: identity, app: app, target: target, label: "Reading accessibility tree")
            return ControlResult(text: tree.text)
        }
    }

    func appScreenshot(
        identity: ClientIdentity, query: String, windowTitle: String?
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.screenRecording, purpose: "take screenshots of an app")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "take a screenshot of \(target.appName)")
            let windows: [SCWindow]
            do {
                windows = try await WindowCapture.windows(of: app.processIdentifier)
            } catch {
                throw ControlError.failed(
                    "Could not list windows: \(error.localizedDescription)")
            }
            guard let window = WindowCapture.pick(from: windows, title: windowTitle) else {
                throw ControlError.failed(
                    windowTitle.map {
                        "\(target.appName) has no window titled `\($0)`. Call `get_app_windows` to list them."
                    } ?? "\(target.appName) has no windows to capture.")
            }
            let screenshotWindows =
                window.isOnScreen
                ? [SkyLight.Window(id: window.windowID, frame: window.frame)] : target.windows
            touchApp(
                identity: identity, app: app, target: target, label: "Taking a screenshot",
                windows: screenshotWindows)
            do {
                let capture = try await WindowCapture.jpeg(of: window)
                touchApp(
                    identity: identity, app: app, target: target, label: "Taking a screenshot",
                    windows: screenshotWindows)
                var text =
                    "A screenshot of the window \"\(window.title ?? "")\" of \(target.appName)."
                if let note = capture.redactionNote {
                    text += " \(note)"
                }
                return ControlResult(text: text, imageJPEG: capture.jpeg)
            } catch {
                throw ControlError.failed(
                    "Could not capture the window: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Tools - app actions

    func click(
        identity: ClientIdentity, query: String, ref: String, button: String?, double: Bool,
        modifiers: [String], global: Bool
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "click in \(target.appName)")
            let wasEngaged = takeover.isEngaged
            let needsGlobal = global || ComputerActions.systemUI.contains(target.bundleID)
            if needsGlobal {
                _ = try await ensureTakeoverConsent(
                    identity: identity,
                    reason: "click in \(target.appName) with the real mouse")
            }
            let context = makeAppContext(identity: identity, app: app, target: target)
            let text = try await actions.click(
                ref: ref, button: button, double: double, modifiers: modifiers, global: global,
                context: context)
            return ControlResult(
                text: text + takeoverNote(wasEngaged: wasEngaged, usedTakeover: needsGlobal))
        }
    }

    func typeText(
        identity: ClientIdentity, query: String, text: String, ref: String?, submit: Bool,
        global: Bool
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "type into \(target.appName)")
            let wasEngaged = takeover.isEngaged
            let needsGlobal = global || ComputerActions.systemUI.contains(target.bundleID)
            if needsGlobal {
                _ = try await ensureTakeoverConsent(
                    identity: identity,
                    reason: "type into \(target.appName) with the real keyboard")
            }
            let context = makeAppContext(identity: identity, app: app, target: target)
            let result = try await actions.typeText(
                text: text, ref: ref, submit: submit, global: global, context: context)
            return ControlResult(
                text: result + takeoverNote(wasEngaged: wasEngaged, usedTakeover: needsGlobal))
        }
    }

    func pressKey(
        identity: ClientIdentity, query: String, key: String, global: Bool
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "press \(key) in \(target.appName)")
            let wasEngaged = takeover.isEngaged
            let needsGlobal = global || ComputerActions.systemUI.contains(target.bundleID)
            if needsGlobal {
                _ = try await ensureTakeoverConsent(
                    identity: identity,
                    reason: "press \(key) in \(target.appName) with the real keyboard")
            }
            let context = makeAppContext(identity: identity, app: app, target: target)
            let result = try await actions.pressKey(spec: key, global: global, context: context)
            return ControlResult(
                text: result + takeoverNote(wasEngaged: wasEngaged, usedTakeover: needsGlobal))
        }
    }

    func scroll(
        identity: ClientIdentity, query: String, direction: String, amount: Int, ref: String?
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "scroll in \(target.appName)")
            let context = makeAppContext(identity: identity, app: app, target: target)
            let text = try await actions.scroll(
                direction: direction, amount: amount, ref: ref, context: context)
            return ControlResult(text: text)
        }
    }

    func hover(identity: ClientIdentity, query: String, ref: String) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "hover over an element in \(target.appName)")
            let context = makeAppContext(identity: identity, app: app, target: target)
            let text = try await actions.hover(ref: ref, context: context)
            return ControlResult(text: text)
        }
    }

    func drag(
        identity: ClientIdentity, query: String, fromRef: String, toRef: String,
        modifiers: [String]
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "drag in \(target.appName)")
            let context = makeAppContext(identity: identity, app: app, target: target)
            let text = try await actions.drag(
                fromRef: fromRef, toRef: toRef, modifiers: modifiers, context: context)
            return ControlResult(text: text)
        }
    }

    func selectMenuItem(
        identity: ClientIdentity, query: String, path: [String]
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try require(.accessibility, purpose: "operate apps")
            let app = try resolveApp(query)
            let target = targetInfo(for: app)
            _ = try await requestAppGrant(
                identity: identity, bundleID: target.bundleID, appName: target.appName,
                icon: target.icon, windowFrames: target.windowFrames,
                actionHint: "use \(target.appName)'s menu bar")
            let context = makeAppContext(identity: identity, app: app, target: target)
            let text = try await actions.selectMenu(path: path, context: context)
            return ControlResult(text: text)
        }
    }

    func launchApp(identity: ClientIdentity, query: String) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            do {
                let running = try resolveApp(query)
                return ControlResult(
                    text:
                        "\(displayName(of: running)) is already running (pid \(running.processIdentifier)). Call `get_app_state` or `get_app_windows` to interact with it."
                )
            } catch ControlError.appNotFound {
                // Not running; look for an installed app below.
            } catch {
                throw error
            }
            guard let url = applicationURL(for: query) else {
                throw ControlError.appNotFound(
                    "\(query)` in the Applications folders. Give its name or bundle ID.")
            }
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
                throw ControlError.failed(
                    "\(url.lastPathComponent) has no bundle ID, so \(AppInfo.displayName) cannot key access to it.")
            }
            let name = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            _ = try await requestAppGrant(
                identity: identity, bundleID: bundleID, appName: name, icon: icon,
                windowFrames: [], actionHint: "launch \(name)")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            } catch {
                throw ControlError.failed(
                    "Could not start \(name): \(error.localizedDescription)")
            }
            return ControlResult(
                text:
                    "Started \(name) (\(bundleID)) in the background. Its windows may take a moment to appear; call `get_app_windows` when ready."
            )
        }
    }

    // MARK: Tools - computer takeover

    func startComputerUse(identity: ClientIdentity, reason: String?) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            if takeover.isEngaged, takeover.clientID == identity.clientID {
                return ControlResult(
                    text:
                        "Computer takeover is already active. Call `stop_computer_use` when finished, and remember the user can pause by using the mouse or keyboard or press \(emergencyShortcut.displayString) to stop immediately."
                )
            }
            let why = (reason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? reason! : "control your Mac with the real mouse and keyboard"
            _ = try await ensureTakeoverConsent(identity: identity, reason: why)
            return ControlResult(
                text:
                    "Computer takeover is active. \(takeoverReminder) Use `screen_*` tools (for example `screen_screenshot`, `screen_click`, `screen_type_text`, and `screen_press_key`) for apps that accessibility cannot drive. Call `stop_computer_use` when finished."
            )
        }
    }

    func stopComputerUse(identity: ClientIdentity) async throws -> ControlResult {
        try await withGate {
            guard takeover.isEngaged else {
                return ControlResult(text: "Computer takeover is not active.")
            }
            guard takeover.clientID == identity.clientID else {
                throw ControlError.busy(
                    "Another client owns computer takeover. Only that client or the user can stop it.")
            }
            endTakeover(reason: "client stopped", restoreCursor: true, hideOverlay: true)
            return ControlResult(text: "Stopped computer takeover.")
        }
    }

    func screenScreenshot(identity: ClientIdentity) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            try require(.screenRecording, purpose: "take a screenshot of the screen")
            do {
                let capture = try await WindowCapture.mainDisplayJPEG()
                var text =
                    "A screenshot of the main display (\(Int(CGDisplayPixelsWide(CGMainDisplayID())))x\(Int(CGDisplayPixelsHigh(CGMainDisplayID()))) pixels) with the real pointer hidden."
                if let note = capture.redactionNote {
                    text += " \(note)"
                }
                return ControlResult(text: text, imageJPEG: capture.jpeg)
            } catch {
                throw ControlError.failed(
                    "Could not capture the screen: \(error.localizedDescription)")
            }
        }
    }

    func screenMove(identity: ClientIdentity, x: Double, y: Double) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let text = try await screenActions.move(
                x: x, y: y, context: makeScreenContext(identity: identity))
            return ControlResult(text: text)
        }
    }

    func screenClick(
        identity: ClientIdentity, x: Double, y: Double, button: String?, double: Bool,
        modifiers: [String]
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let text = try await screenActions.click(
                x: x, y: y, button: button, double: double, modifiers: modifiers,
                context: makeScreenContext(identity: identity))
            return ControlResult(text: text)
        }
    }

    func screenDrag(
        identity: ClientIdentity, fromX: Double, fromY: Double, toX: Double, toY: Double,
        modifiers: [String]
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let text = try await screenActions.drag(
                fromX: fromX, fromY: fromY, toX: toX, toY: toY, modifiers: modifiers,
                context: makeScreenContext(identity: identity))
            return ControlResult(text: text)
        }
    }

    func screenScroll(
        identity: ClientIdentity, x: Double?, y: Double?, direction: String, amount: Int
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let text = try await screenActions.scroll(
                x: x, y: y, direction: direction, amount: amount,
                context: makeScreenContext(identity: identity))
            return ControlResult(text: text)
        }
    }

    func screenTypeText(identity: ClientIdentity, text: String) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let result = try await screenActions.typeText(
                text: text, context: makeScreenContext(identity: identity))
            return ControlResult(text: result)
        }
    }

    func screenPressKey(
        identity: ClientIdentity, key: String
    ) async throws -> ControlResult {
        try await withGate {
            try await checkpoint()
            try requireActiveTakeover(identity)
            let text = try await screenActions.pressKey(
                spec: key, context: makeScreenContext(identity: identity))
            return ControlResult(text: text)
        }
    }

    // MARK: Gate & checkpoints

    private func withGate<T>(_ body: () async throws -> T) async throws -> T {
        await gate.acquire()
        defer { gate.release() }
        try checkNotEmergency()
        return try await body()
    }

    private func checkNotEmergency() throws {
        if emergencyStopped { throw ControlError.emergencyStopped }
        if serverStopped { throw ControlError.serverStopped }
    }

    /// Called before and after delays and before posting any input. While takeover is
    /// paused, this waits for the user's Keep Going / Stop decision.
    private func checkpoint() async throws {
        try checkNotEmergency()
        while takeover.isPaused {
            let keepGoing = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                pauseWaiters.append(continuation)
            }
            if !keepGoing { throw ControlError.takeoverStopped }
            try checkNotEmergency()
        }
    }

    private func requireActiveTakeover(_ identity: ClientIdentity) throws {
        try checkNotEmergency()
        guard takeover.isEngaged else { throw ControlError.noActiveTakeover }
        guard takeover.clientID == identity.clientID else {
            throw ControlError.busy(
                "Another client is using computer takeover. Wait until it stops.")
        }
    }

    // MARK: Takeover consent & pause state machine

    private func ensureTakeoverConsent(
        identity: ClientIdentity, reason: String
    ) async throws -> Bool {
        try checkNotEmergency()
        switch takeover {
        case .active(let id, _, _), .paused(let id, _, _, _):
            if id == identity.clientID { return false }
            throw ControlError.busy(
                "Another client is using computer takeover. Wait until it stops.")
        case .awaitingConsent(let id, _, _):
            if id == identity.clientID { return false }
            throw ControlError.busy("Another client is asking for computer takeover.")
        case .idle:
            break
        }

        try require(.accessibility, purpose: "send input to apps and control the computer")
        try require(
            .inputMonitoring,
            purpose: "notice your mouse and keyboard and listen for your stop shortcut")
        guard inputMonitor.start() else {
            throw ControlError.missingPermission(
                .inputMonitoring,
                purpose: "notice your mouse and keyboard and listen for your stop shortcut")
        }

        let promptID = UUID()
        takeover = .awaitingConsent(
            clientID: identity.clientID, clientName: identity.clientName, reason: reason)
        let approved = await interactive.presentTakeoverConsent(
            TakeoverConsentPrompt(
                id: promptID, clientName: identity.clientName, reason: reason,
                stopShortcut: emergencyShortcut.displayString))
        if emergencyStopped {
            takeover = .idle
            throw ControlError.emergencyStopped
        }
        if serverStopped {
            takeover = .idle
            throw ControlError.serverStopped
        }
        guard approved else {
            takeover = .idle
            throw ControlError.deniedTakeover
        }

        let now = Date()
        let overlayID = overlayID(for: identity.clientID)
        takeoverStartedAt = now
        takeoverOverlayID = overlayID
        takeoverSavedCursor = CGEvent(source: nil)?.location
        takeover = .active(
            clientID: identity.clientID, clientName: identity.clientName, since: now)
        overlay.showTakeover(chat: overlayID, name: identity.clientName)
        // Clicking "Allow" produces a mouse-up after the prompt closes; don't let that
        // count as the user interrupting the takeover they just approved.
        suppressInputUntil = Date().addingTimeInterval(0.5)
        return true
    }

    /// Called from the global input tap whenever the user touches the mouse or keyboard.
    private func userInputDetected(_ reason: String) {
        guard !emergencyStopped, Date() >= suppressInputUntil else { return }
        guard case let .active(clientID, clientName, _) = takeover else { return }
        takeover = .paused(
            clientID: clientID, clientName: clientName, reason: reason, since: Date())
        overlay.setTakeoverPaused(true)
        let prompt = PausePrompt(
            id: UUID(), clientName: clientName, reason: reason,
            stopShortcut: emergencyShortcut.displayString)
        pausePromptID = prompt.id
        pauseTask = Task { [weak self] in
            guard let self else { return }
            let decision = await self.interactive.presentPausePrompt(prompt)
            self.resolvePause(id: prompt.id, decision: decision)
        }
    }

    private func resolvePause(id: UUID, decision: PauseDecision) {
        guard pausePromptID == id else { return }
        pausePromptID = nil
        pauseTask = nil
        resolvePauseState(keepGoing: decision == .keepGoing, userInitiated: true)
    }

    private func resolvePauseState(keepGoing: Bool, userInitiated: Bool) {
        guard case let .paused(clientID, clientName, reason, _) = takeover else { return }
        if keepGoing {
            guard let started = takeoverStartedAt else { return }
            takeover = .active(clientID: clientID, clientName: clientName, since: started)
            overlay.setTakeoverPaused(false)
            suppressInputUntil = Date().addingTimeInterval(0.4)
            let waiters = pauseWaiters
            pauseWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: true) }
            record(
                clientName: clientName, tool: "computer_use", appName: nil,
                summary: "You let computer takeover continue after it paused because you \(reason)",
                outcome: .info)
            return
        }
        endTakeover(
            reason: userInitiated ? "user stopped" : "emergency stop",
            restoreCursor: false, hideOverlay: true)
        record(
            clientName: clientName, tool: "computer_use", appName: nil,
            summary: userInitiated
                ? "You stopped computer takeover after it paused because you \(reason)"
                : "Computer takeover ended",
            outcome: .info)
    }

    private func endTakeover(reason: String, restoreCursor: Bool, hideOverlay: Bool) {
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        pauseTask?.cancel()
        pauseTask = nil
        pausePromptID = nil
        interactive.cancelAll()
        if restoreCursor, let saved = takeoverSavedCursor {
            CGWarpMouseCursorPosition(saved)
        }
        takeover = .idle
        takeoverStartedAt = nil
        takeoverSavedCursor = nil
        if let overlayID = takeoverOverlayID {
            if hideOverlay {
                overlay.hideTakeover()
            }
            overlay.hide(chat: overlayID)
        }
        takeoverOverlayID = nil
        for waiter in waiters { waiter.resume(returning: false) }
    }

    // MARK: Consents

    private func requestAppGrant(
        identity: ClientIdentity, bundleID: String, appName: String, icon: NSImage?,
        windowFrames: [CGRect], actionHint: String?
    ) async throws -> AppGrant {
        try checkNotEmergency()
        expireStaleGrants()
        if let index = grants.firstIndex(where: {
            $0.clientID == identity.clientID && $0.bundleID == bundleID
        }) {
            let now = Date()
            var updated = grants[index]
            updated.lastUsedAt = now
            grants[index] = updated
            return updated
        }
        let key = "\(identity.clientID)|\(bundleID)"
        if let pending = appConsentInFlight[key] {
            let approved = await pending.value
            if approved, let grant = grants.first(where: {
                $0.clientID == identity.clientID && $0.bundleID == bundleID
            }) {
                return grant
            }
            if emergencyStopped { throw ControlError.emergencyStopped }
            throw ControlError.deniedApp(appName)
        }

        let prompt = AppConsentPrompt(
            id: UUID(), clientName: identity.clientName, appName: appName, bundleID: bundleID,
            icon: icon, windowFrames: windowFrames,
            sensitive: ControlPolicy.sensitive.contains(bundleID), actionHint: actionHint)
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            return await self.interactive.presentAppConsent(prompt)
        }
        appConsentInFlight[key] = task
        let approved = await task.value
        appConsentInFlight.removeValue(forKey: key)
        if emergencyStopped { throw ControlError.emergencyStopped }
        if serverStopped { throw ControlError.serverStopped }
        guard approved else { throw ControlError.deniedApp(appName) }
        let now = Date()
        let grant = AppGrant(
            clientID: identity.clientID, clientName: identity.clientName, bundleID: bundleID,
            appName: appName, grantedAt: now, lastUsedAt: now)
        grants.append(grant)
        grants.sort { $0.grantedAt > $1.grantedAt }
        return grant
    }

    // MARK: Contexts

    private func touchApp(
        identity: ClientIdentity, app: NSRunningApplication, target: AppTarget, label: String,
        windows: [SkyLight.Window]? = nil
    ) {
        let overlayID = overlayID(for: identity.clientID)
        let pid = app.processIdentifier
        for window in windows ?? target.windows {
            overlay.touchApp(
                chat: overlayID, name: identity.clientName, label: label, window: window, pid: pid)
        }
    }

    private func makeAppContext(
        identity: ClientIdentity, app: NSRunningApplication, target: AppTarget
    ) -> AppActionContext {
        AppActionContext(
            app: app, bundleID: target.bundleID, appName: target.appName,
            clientID: identity.clientID, clientName: identity.clientName,
            overlayID: overlayID(for: identity.clientID), delay: actionDelay,
            refs: refsByClient[identity.clientID] ?? [:],
            checkpoint: { [weak self] in
                guard let self else {
                    throw ControlError.failed("\(AppInfo.displayName) is shutting down.")
                }
                try await self.checkpoint()
            })
    }

    private func makeScreenContext(identity: ClientIdentity) -> ScreenActionContext {
        ScreenActionContext(
            clientID: identity.clientID, clientName: identity.clientName,
            overlayID: overlayID(for: identity.clientID), delay: actionDelay,
            checkpoint: { [weak self] in
                guard let self else {
                    throw ControlError.failed("\(AppInfo.displayName) is shutting down.")
                }
                try await self.checkpoint()
            })
    }

    private var takeoverReminder: String {
        "The user can pause by moving the mouse, clicking, typing, or scrolling, or press \(emergencyShortcut.displayString) to stop immediately."
    }

    private func takeoverNote(wasEngaged: Bool, usedTakeover: Bool) -> String {
        guard usedTakeover, !wasEngaged, takeover.isEngaged else { return "" }
        return " Computer takeover is now active; call `stop_computer_use` when finished."
    }

    private func overlayID(for clientID: String) -> UUID {
        if let id = overlayIDs[clientID] { return id }
        let id = UUID()
        overlayIDs[clientID] = id
        return id
    }

    // MARK: App resolution & permissions

    private func require(_ permission: ComputerPermission, purpose: String) throws {
        let current = PermissionSnapshot.current()
        if current != permissions { permissions = current }
        guard current.isGranted(permission) else {
            throw ControlError.missingPermission(permission, purpose: purpose)
        }
    }

    private func resolveApp(_ query: String) throws -> NSRunningApplication {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy != .prohibited
        }
        if query.lowercased().hasPrefix("pid "),
            let pid = pid_t(query.dropFirst(4).trimmingCharacters(in: .whitespaces))
        {
            guard let app = running.first(where: { $0.processIdentifier == pid }) else {
                throw ControlError.appNotFound("pid \(pid)")
            }
            return app
        }
        if let exact = running.first(where: { $0.bundleIdentifier == query }) {
            return exact
        }
        let matches = running.filter {
            displayName(of: $0).compare(query, options: .caseInsensitive) == .orderedSame
        }
        guard let match = matches.first else { throw ControlError.appNotFound(query) }
        guard matches.count == 1 else {
            let options = matches.map {
                "`\(displayName(of: $0))` pid \($0.processIdentifier)"
            }.joined(separator: ", ")
            throw ControlError.ambiguousApp(query, options)
        }
        return match
    }

    private func displayName(of app: NSRunningApplication) -> String {
        app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)"
    }

    private func targetInfo(for app: NSRunningApplication) -> AppTarget {
        let bundleID = app.bundleIdentifier ?? ""
        let windows = ScreenGeometry.onScreenWindows(pid: app.processIdentifier)
        return AppTarget(
            bundleID: bundleID,
            appName: displayName(of: app),
            icon: app.icon,
            windowFrames: windows.map(\.frame),
            windows: windows,
            running: app)
    }

    private func applicationURL(for query: String) -> URL? {
        if query.contains("."),
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query)
        {
            return url
        }
        let folders = [
            "/Applications", "/Applications/Utilities", "/System/Applications",
            "/System/Applications/Utilities", NSHomeDirectory() + "/Applications",
        ]
        let fileName = query.lowercased().hasSuffix(".app") ? query : query + ".app"
        for folder in folders {
            let apps = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            if let match = apps.first(where: {
                $0.compare(fileName, options: .caseInsensitive) == .orderedSame
            }) {
                return URL(fileURLWithPath: folder).appending(path: match)
            }
        }
        return nil
    }
}

/// FIFO async lock so only one action uses the overlays and input at a time.
@MainActor
final class ActionGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
