import AppKit
import SwiftUI

/// Interactive overlay panels: per-app consent over the app, full takeover consent,
/// and the pause banner shown when the user takes back control during takeover.
@MainActor
final class InteractiveOverlayController {
    private enum ActivePrompt {
        case appConsent(id: UUID, continuation: CheckedContinuation<Bool, Never>)
        case takeoverConsent(id: UUID, continuation: CheckedContinuation<Bool, Never>)
        case pause(id: UUID, continuation: CheckedContinuation<PauseDecision, Never>)
    }

    private var interactivePanel: NSPanel?
    private var dimPanels: [NSPanel] = []
    private var activePrompt: ActivePrompt?

    private enum Level {
        static let dim = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        static let consent = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        static let pauseHUD = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
    }

    // MARK: App consent

    func presentAppConsent(_ prompt: AppConsentPrompt) async -> Bool {
        if activePrompt != nil { cancelAll() }

        let targetScreen = screen(for: prompt)
        let area = ScreenGeometry.area(of: targetScreen)
        let localRects: [CGRect] = prompt.windowFrames.compactMap { frame in
            let local = ScreenGeometry.localRect(fromCG: frame, on: targetScreen)
            let clipped = local.intersection(CGRect(origin: .zero, size: area.size))
            return clipped.width > 2 && clipped.height > 2 ? clipped : nil
        }

        let id = prompt.id
        let view = AppConsentOverlayView(
            prompt: prompt, screenSize: area.size, localRects: localRects,
            onDecision: { [weak self] approved in
                Task { @MainActor in self?.resolveAppConsent(id: id, approved: approved) }
            })
        let panel = Self.makeInteractivePanel(level: Level.consent, content: view)
        show(panel, on: targetScreen, dimOthers: true)

        return await withCheckedContinuation { continuation in
            activePrompt = .appConsent(id: id, continuation: continuation)
        }
    }

    private func resolveAppConsent(id: UUID, approved: Bool) {
        guard case let .appConsent(activeID, continuation) = activePrompt, activeID == id else {
            return
        }
        activePrompt = nil
        closePanels()
        continuation.resume(returning: approved)
    }

    // MARK: Takeover consent

    func presentTakeoverConsent(_ prompt: TakeoverConsentPrompt) async -> Bool {
        if activePrompt != nil { cancelAll() }

        let targetScreen = ScreenGeometry.screen(containing: ScreenGeometry.mouseCGPoint)
        let id = prompt.id
        let view = TakeoverConsentOverlayView(
            prompt: prompt,
            onDecision: { [weak self] approved in
                Task { @MainActor in self?.resolveTakeoverConsent(id: id, approved: approved) }
            })
        let panel = Self.makeInteractivePanel(level: Level.consent, content: view)
        show(panel, on: targetScreen, dimOthers: true)

        return await withCheckedContinuation { continuation in
            activePrompt = .takeoverConsent(id: id, continuation: continuation)
        }
    }

    private func resolveTakeoverConsent(id: UUID, approved: Bool) {
        guard case let .takeoverConsent(activeID, continuation) = activePrompt, activeID == id else {
            return
        }
        activePrompt = nil
        closePanels()
        continuation.resume(returning: approved)
    }

    // MARK: Pause HUD

    func presentPausePrompt(_ prompt: PausePrompt) async -> PauseDecision {
        if activePrompt != nil { cancelAll() }

        let targetScreen = ScreenGeometry.screen(containing: ScreenGeometry.mouseCGPoint)
        let area = ScreenGeometry.area(of: targetScreen)
        let id = prompt.id
        let view = PausePromptView(
            prompt: prompt,
            onDecision: { [weak self] decision in
                Task { @MainActor in self?.resolvePause(id: id, decision: decision) }
            })
        let hosting = NSHostingView(rootView: view)
        let width: CGFloat = 660
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 170)
        hosting.layoutSubtreeIfNeeded()
        let height = max(150, hosting.fittingSize.height)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let panel = KeyableOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        Configure.interactivePanel(panel, level: Level.pauseHUD)
        panel.contentView = hosting

        let topLeft = CGRect(
            x: area.midX - width / 2, y: area.minY + 48, width: width, height: height)
        let cocoaRect = ScreenGeometry.windowRect(
            fromCGRect: topLeft, size: CGSize(width: width, height: height))
        panel.setFrame(cocoaRect, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        interactivePanel = panel

        return await withCheckedContinuation { continuation in
            activePrompt = .pause(id: id, continuation: continuation)
        }
    }

    private func resolvePause(id: UUID, decision: PauseDecision) {
        guard case let .pause(activeID, continuation) = activePrompt, activeID == id else {
            return
        }
        activePrompt = nil
        closePanels()
        continuation.resume(returning: decision)
    }

    // MARK: Cancel

    /// Resolves any prompt as denied/stopped and closes its panels. Used by emergency stop
    /// and when the server or app shuts down.
    func cancelAll() {
        guard let active = activePrompt else {
            closePanels()
            return
        }
        activePrompt = nil
        closePanels()
        switch active {
        case .appConsent(_, let continuation):
            continuation.resume(returning: false)
        case .takeoverConsent(_, let continuation):
            continuation.resume(returning: false)
        case .pause(_, let continuation):
            continuation.resume(returning: .stop)
        }
    }

    // MARK: Panels

    private func screen(for prompt: AppConsentPrompt) -> NSScreen {
        if !prompt.windowFrames.isEmpty {
            let union = prompt.windowFrames.dropFirst().reduce(prompt.windowFrames[0]) {
                $0.union($1)
            }
            let center = CGPoint(x: union.midX, y: union.midY)
            return ScreenGeometry.screen(containing: center)
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    private func show(_ panel: NSPanel, on screen: NSScreen, dimOthers: Bool) {
        panel.setFrame(screen.frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        interactivePanel = panel

        guard dimOthers else { return }
        for other in NSScreen.screens where other != screen {
            let dim = NSPanel(
                contentRect: other.frame, styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            dim.isOpaque = false
            dim.backgroundColor = .clear
            dim.hasShadow = false
            dim.ignoresMouseEvents = true
            dim.level = Level.dim
            dim.collectionBehavior = [
                .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
            ]
            dim.isReleasedWhenClosed = false
            dim.contentView = NSHostingView(
                rootView: Color.black.opacity(0.58).ignoresSafeArea())
            dim.setFrame(other.frame, display: true)
            dim.orderFrontRegardless()
            dimPanels.append(dim)
        }
    }

    private func closePanels() {
        interactivePanel?.orderOut(nil)
        interactivePanel = nil
        for panel in dimPanels {
            panel.orderOut(nil)
        }
        dimPanels.removeAll()
    }

    private static func makeInteractivePanel(level: NSWindow.Level, content: some View) -> NSPanel {
        let panel = KeyableOverlayPanel(
            contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        Configure.interactivePanel(panel, level: level)
        panel.contentView = NSHostingView(rootView: content)
        return panel
    }
}

final class KeyableOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
enum Configure {
    static func interactivePanel(_ panel: NSPanel, level: NSWindow.Level) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = level
        panel.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
        ]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
    }
}

// MARK: - App consent view

struct AppConsentOverlayView: View {
    let prompt: AppConsentPrompt
    let screenSize: CGSize
    let localRects: [CGRect]
    let onDecision: (Bool) -> Void

    @State private var acknowledged = false
    @State private var submitted = false

    private var unionRect: CGRect? {
        localRects.dropFirst().reduce(localRects.first) { current, rect in
            current?.union(rect) ?? rect
        }
    }

    private var cardPosition: CGPoint {
        let cardWidth: CGFloat = 520
        let cardHeight: CGFloat = prompt.sensitive ? 390 : 300
        let halfW = cardWidth / 2
        let halfH = cardHeight / 2
        let centerX = unionRect?.midX ?? screenSize.width / 2
        let centerY = unionRect?.midY ?? screenSize.height / 2
        return CGPoint(
            x: min(max(centerX, halfW + 20), max(halfW + 20, screenSize.width - halfW - 20)),
            y: min(max(centerY, halfH + 20), max(halfH + 20, screenSize.height - halfH - 20)))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                var path = Path(CGRect(origin: .zero, size: size))
                for rect in localRects {
                    let cutout = rect.insetBy(dx: -6, dy: -6)
                    path.addPath(Path(roundedRect: cutout, cornerRadius: 14))
                }
                context.fill(
                    path, with: .color(.black.opacity(0.58)), style: FillStyle(eoFill: true))
            }
            .frame(width: screenSize.width, height: screenSize.height)

            ForEach(Array(localRects.enumerated()), id: \.offset) { _, rect in
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(OverlayPalette.attention, lineWidth: 3)
                    .frame(width: rect.width + 12, height: rect.height + 12)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            }

            card
                .frame(width: 520)
                .position(cardPosition)
        }
        .frame(width: screenSize.width, height: screenSize.height, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                if let icon = prompt.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 52, height: 52)
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 38))
                        .frame(width: 52, height: 52)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allow “\(prompt.clientName)” to control “\(prompt.appName)”?")
                        .font(.system(size: 19, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(prompt.bundleID)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let hint = prompt.actionHint, !hint.isEmpty {
                Text("It is trying to \(hint).")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
            }

            Text(
                "The agent will be able to read what this app shows and click, type, scroll, and drag in it. You will see a cursor indicator and a short delay before each action, and you can revoke access at any time in \(AppInfo.displayName)."
            )
            .font(.system(size: 13))
            .foregroundStyle(.white.opacity(0.78))
            .fixedSize(horizontal: false, vertical: true)

            if prompt.sensitive {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Sensitive app", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.75, blue: 0.2))
                    Text(
                        "\(prompt.appName) can run commands, change system settings, or hold secrets. An agent that controls it can do anything you can."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                    Toggle(
                        "I understand and want to allow access to \(prompt.appName)",
                        isOn: $acknowledged
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12, weight: .medium))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(red: 1.0, green: 0.6, blue: 0.1).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            Color(red: 1.0, green: 0.65, blue: 0.2).opacity(0.45), lineWidth: 1))
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Don’t Allow") { submit(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow Access") { submit(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(OverlayPalette.attention)
                    .disabled(prompt.sensitive && !acknowledged)
            }
        }
        .padding(24)
        .foregroundStyle(.white)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.10, green: 0.10, blue: 0.12))
                .shadow(color: .black.opacity(0.55), radius: 28, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }

    private func submit(_ approved: Bool) {
        guard !submitted else { return }
        submitted = true
        onDecision(approved)
    }
}

// MARK: - Takeover consent view

struct TakeoverConsentOverlayView: View {
    let prompt: TakeoverConsentPrompt
    let onDecision: (Bool) -> Void

    @State private var submitted = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
            card
                .frame(width: 540)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(OverlayPalette.attention)
                    .frame(width: 46, height: 46)
                    .background(OverlayPalette.attention.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allow “\(prompt.clientName)” to take over your Mac?")
                        .font(.system(size: 19, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if !prompt.reason.isEmpty {
                        Text("It wants to \(prompt.reason).")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                bullet(
                    "cursorarrow.motionlines",
                    "It can move the real mouse, click, scroll, and type anywhere, including in apps you have not approved individually."
                )
                bullet(
                    "hand.raised",
                    "Move the mouse, click, type, or scroll at any time to pause it. \(AppInfo.displayName) will ask whether to stop or keep going."
                )
                bullet(
                    "keyboard",
                    "Press \(prompt.stopShortcut) to cut off all computer control immediately."
                )
                bullet(
                    "menubar.rectangle",
                    "You can also stop it from the \(AppInfo.displayName) menu bar item or dashboard."
                )
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Don’t Allow") { submit(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow Computer Use") { submit(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(OverlayPalette.attention)
            }
        }
        .padding(26)
        .foregroundStyle(.white)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.10, green: 0.10, blue: 0.12))
                .shadow(color: .black.opacity(0.55), radius: 28, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(OverlayPalette.attention)
                .frame(width: 18)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submit(_ approved: Bool) {
        guard !submitted else { return }
        submitted = true
        onDecision(approved)
    }
}

// MARK: - Pause view

struct PausePromptView: View {
    let prompt: PausePrompt
    let onDecision: (PauseDecision) -> Void

    @State private var submitted = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(OverlayPalette.paused)
            VStack(alignment: .leading, spacing: 5) {
                Text("Computer use paused")
                    .font(.system(size: 16, weight: .semibold))
                Text("“\(prompt.clientName)” paused because you \(prompt.reason).")
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Keep going lets it continue from where it left off. Stop ends this takeover. Press \(prompt.stopShortcut) to cut off all computer control immediately.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 8) {
                Button("Keep Going") { submit(.keepGoing) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Button("Stop Computer Use") { submit(.stop) }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 640, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(OverlayPalette.paused.opacity(0.5), lineWidth: 1.5))
    }

    private func submit(_ decision: PauseDecision) {
        guard !submitted else { return }
        submitted = true
        onDecision(decision)
    }
}
