import AppKit
import Combine
import Sparkle
import SwiftUI

@main
@MainActor
enum ConnorsApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let control = ControlCenter()
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private var oauth: OAuthStore?
    private var gateway: MCPGateway?
    private var cancellables: Set<AnyCancellable> = []
    private var mainWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var refreshTimer: Timer?
    private var serverGeneration = 0

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu(target: self)
        setupStatusItem()

        control.onNeedsAttention = { [weak self] in
            self?.showMainWindow(activate: true)
        }
        control.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusItem()
                self?.updateWindowTitle()
            }
            .store(in: &cancellables)

        showMainWindow(activate: true)
        control.startMonitoring()
        restartServer(port: control.port, allowPortFallback: control.isFirstLaunch)

        // Vision's OCR model takes seconds to load on first use; warm it in
        // the background so the first screenshot's secret scan is already warm.
        DispatchQueue.global(qos: .utility).async { ScreenshotRedactor.warmUp() }

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.control.refreshPermissions()
                self?.control.refreshLaunchAtLoginStatus()
                self?.updateStatusItem()
            }
            .store(in: &cancellables)

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.control.refreshPermissions()
                self.control.expireStaleGrants()
                self.updateStatusItem()
                await self.control.refreshClients()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        control.shutdown()
        let gateway = gateway
        let oauth = oauth
        Task {
            await gateway?.stop()
            await oauth?.denyAllPending()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        showMainWindow(activate: true)
        return true
    }

    // MARK: Server lifecycle

    func restartServer(port: Int, allowPortFallback: Bool = false) {
        guard (1...65535).contains(port) else {
            control.setServerStatus(.failed("Port must be between 1 and 65535."))
            return
        }
        control.notePortChosen(port)
        Task { @MainActor in
            await self.startServer(port: port, allowPortFallback: allowPortFallback)
        }
    }

    func stopServer() {
        serverGeneration += 1
        let generation = serverGeneration
        control.handleServerStopped()
        control.setServerStatus(.stopped)
        Task { @MainActor in
            await self.control.denyAllPendingAuthorizations()
            if let oldGateway = self.gateway {
                self.gateway = nil
                await oldGateway.stop()
            }
            if let oldOAuth = self.oauth {
                await oldOAuth.denyAllPending()
            }
            guard generation == self.serverGeneration else { return }
            self.oauth = nil
            self.control.oauthStore = nil
            await self.control.refreshClients()
        }
    }

    private func startServer(port requestedPort: Int, allowPortFallback: Bool) async {
        serverGeneration += 1
        let generation = serverGeneration
        control.handleServerStarting()
        control.setServerStatus(.starting)

        if let oldGateway = gateway {
            gateway = nil
            await oldGateway.stop()
        }
        await control.denyAllPendingAuthorizations()
        if let oldOAuth = oauth {
            await oldOAuth.denyAllPending()
        }
        guard generation == serverGeneration else { return }

        // Only a fresh install may fall back to a free port when the default is
        // busy. On later launches, keep the configured port: moving silently
        // would break every existing client's URL.
        let port: Int
        if allowPortFallback {
            port = PortAvailability.availablePort(preferring: requestedPort)
            if port != requestedPort {
                control.notePortChosen(port)
            }
        } else {
            port = requestedPort
        }
        control.setServerStatus(.starting)

        let oauth = OAuthStore(port: port)
        self.oauth = oauth
        control.oauthStore = oauth
        await oauth.setOnChange { [weak control] in
            Task { @MainActor in
                await control?.refreshClients()
            }
        }

        let control = self.control
        let gateway = MCPGateway(
            port: port,
            oauth: oauth,
            presentAuthorization: { [weak control] request in
                await control?.presentAuthorization(request, oauth: oauth)
            },
            makeServer: {
                await MCPService.makeServer(control: control, oauth: oauth)
            })
        self.gateway = gateway

        do {
            try await gateway.start()
            guard generation == serverGeneration else {
                await gateway.stop()
                return
            }
            control.setServerStatus(.running(port: port))
            await control.refreshClients()
        } catch {
            guard generation == serverGeneration else { return }
            self.gateway = nil
            control.setServerStatus(
                .failed(Self.friendlyServerError(error, port: port)))
        }
    }

    private static func friendlyServerError(_ error: Error, port: Int) -> String {
        let description = "\(error)"
        if description.localizedCaseInsensitiveContains("address already in use")
            || description.localizedCaseInsensitiveContains("errno: 48")
        {
            return "Port \(port) is already in use. Choose another port in Settings."
        }
        return error.localizedDescription
    }

    // MARK: Window

    func showMainWindow(activate: Bool) {
        if mainWindow == nil {
            let control = self.control
            let root = RootView(
                control: control,
                onRestartServer: { [weak self] port in self?.restartServer(port: port) },
                onStopServer: { [weak self] in self?.stopServer() })
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            window.title = AppInfo.displayName
            window.contentViewController = NSHostingController(rootView: root)
            window.minSize = NSSize(width: 880, height: 580)
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("ConnorsMainWindow")
            window.center()
            mainWindow = window
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        updateWindowTitle()
    }

    private func updateWindowTitle() {
        guard let mainWindow else { return }
        switch control.serverStatus {
        case .running(let port):
            mainWindow.title = "\(AppInfo.displayName) — 127.0.0.1:\(port)"
        case .failed:
            mainWindow.title = "\(AppInfo.displayName) — Server error"
        default:
            mainWindow.title = AppInfo.displayName
        }
    }

    // MARK: Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "cursorarrow.rays", accessibilityDescription: AppInfo.displayName)
            button.image?.isTemplate = true
            button.toolTip = AppInfo.displayName
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch control.takeover {
        case .paused:
            symbol = "pause.circle.fill"
            button.contentTintColor = NSColor(red: 0.25, green: 0.55, blue: 1.0, alpha: 1)
        case .active:
            symbol = "cursorarrow.motionlines"
            button.contentTintColor = NSColor(red: 1.0, green: 0.55, blue: 0.0, alpha: 1)
        case .awaitingConsent:
            symbol = "questionmark.circle.fill"
            button.contentTintColor = NSColor(red: 1.0, green: 0.55, blue: 0.0, alpha: 1)
        case .idle:
            if control.emergencyStopped {
                symbol = "hand.raised.fill"
                button.contentTintColor = .systemRed
            } else if !control.serverStatus.isRunning {
                symbol = "exclamationmark.triangle.fill"
                button.contentTintColor = .systemOrange
            } else {
                symbol = "cursorarrow.rays"
                button.contentTintColor = nil
            }
        }
        button.image = NSImage(
            systemSymbolName: symbol, accessibilityDescription: AppInfo.displayName)
        button.image?.isTemplate = true
        var tooltip = "\(AppInfo.displayName) — \(control.serverStatus.label)"
        if control.takeover.isEngaged {
            tooltip += "\n\(control.takeover.summary)"
        }
        if control.emergencyStopped {
            tooltip += "\nEmergency stop active"
        }
        button.toolTip = tooltip
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(
            title: "\(AppInfo.displayName) — \(control.serverStatus.label)", action: nil,
            keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        if control.serverStatus.port != nil {
            let copy = NSMenuItem(
                title: "Copy MCP URL", action: #selector(copyURLFromMenu), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }

        let updates = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: "")
        updates.target = updaterController
        menu.addItem(updates)

        menu.addItem(.separator())

        let takeover = NSMenuItem(
            title: control.takeover.summary, action: nil, keyEquivalent: "")
        takeover.isEnabled = false
        menu.addItem(takeover)

        if control.takeover.isEngaged {
            let end = NSMenuItem(
                title: "End Computer Takeover", action: #selector(endTakeoverFromMenu),
                keyEquivalent: "")
            end.target = self
            menu.addItem(end)
        }

        if control.emergencyStopped {
            let resume = NSMenuItem(
                title: "Resume Computer Control", action: #selector(resumeFromMenu),
                keyEquivalent: "")
            resume.target = self
            menu.addItem(resume)
        } else {
            let stop = NSMenuItem(
                title: "Stop All Computer Control", action: #selector(emergencyStopFromMenu),
                keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }

        menu.addItem(.separator())

        let open = NSMenuItem(
            title: "Open \(AppInfo.displayName)", action: #selector(openFromMenu),
            keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let quit = NSMenuItem(
            title: "Quit \(AppInfo.displayName)", action: #selector(quitFromMenu),
            keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func copyURLFromMenu() {
        guard let port = control.serverStatus.port else { return }
        let url = "http://127.0.0.1:\(port)/mcp"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    @objc private func endTakeoverFromMenu() {
        control.stopComputerUseFromUser()
    }

    @objc private func emergencyStopFromMenu() {
        control.emergencyStop()
    }

    @objc private func resumeFromMenu() {
        control.resumeAfterEmergencyStop()
    }

    @objc private func openFromMenu() {
        showMainWindow(activate: true)
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    @objc private func aboutFromMenu() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    // MARK: Main menu

    private static func makeMainMenu(target: AppDelegate) -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: AppInfo.displayName)
        let about = NSMenuItem(
            title: "About \(AppInfo.displayName)", action: #selector(aboutFromMenu),
            keyEquivalent: "")
        about.target = target
        appMenu.addItem(about)
        let checkForUpdates = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: "")
        checkForUpdates.target = target.updaterController
        appMenu.addItem(checkForUpdates)
        appMenu.addItem(.separator())
        let hide = NSMenuItem(
            title: "Hide \(AppInfo.displayName)", action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h")
        appMenu.addItem(hide)
        let hideOthers = NSMenuItem(
            title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(
            title: "Quit \(AppInfo.displayName)", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(
            withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(
            withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(
            withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(
            withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(
            withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(
            withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(
            withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m")
        window.addItem(
            withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(
            withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: "")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        return main
    }
}
