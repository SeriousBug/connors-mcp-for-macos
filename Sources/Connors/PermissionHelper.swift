import AppKit
import SwiftUI

/// A floating helper shown next to System Settings when the user clicks Grant.
/// It explains the permission step and provides the app icon as a drag source, so
/// the app can be dragged into the privacy list even if it isn't listed yet.
@MainActor
final class PermissionHelperController {
    private var panel: NSPanel?
    private var monitorTask: Task<Void, Never>?
    private var onChange: (() -> Void)?

    func show(for permission: ComputerPermission, onChange: @escaping () -> Void) {
        close()
        self.onChange = onChange

        let view = PermissionHelperView(
            permission: permission,
            appName: AppInfo.displayName,
            appURL: Bundle.main.bundleURL,
            icon: NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)
                ?? NSImage(),
            onClose: { [weak self] in self?.close() },
            onRestart: { [weak self] in self?.restartApp() })

        let width: CGFloat = 380
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 480)
        hosting.layoutSubtreeIfNeeded()
        let height = max(360, hosting.fittingSize.height)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle,
        ]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = hosting
        self.panel = panel

        // Start near the top-right, then dock next to System Settings once its window appears.
        place(panel, nextTo: nil)
        panel.orderFrontRegardless()

        monitorTask = Task { [weak self] in
            for _ in 0..<40 {
                if Task.isCancelled { return }
                guard let self, let panel = self.panel else { return }
                if permission.isGranted {
                    self.close()
                    return
                }
                if let frame = Self.systemSettingsWindowFrame() {
                    self.place(panel, nextTo: frame)
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }

            while !Task.isCancelled {
                guard let self, self.panel != nil else { return }
                if permission.isGranted {
                    try? await Task.sleep(for: .milliseconds(700))
                    if permission.isGranted { self.close() }
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func close() {
        monitorTask?.cancel()
        monitorTask = nil
        panel?.orderOut(nil)
        panel = nil
        let callback = onChange
        onChange = nil
        callback?()
    }

    /// Quits this instance and opens a fresh copy. TCC sometimes keeps reporting the old
    /// trust state for a running process, and macOS itself asks for a restart after
    /// granting Screen Recording, so offer it directly from the helper.
    private func restartApp() {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else {
            NSApp.terminate(nil)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        var environment = ProcessInfo.processInfo.environment
        environment["CONNORS_MCP_RELAUNCH_PATH"] = appURL.path
        process.environment = environment
        process.arguments = ["-c", "sleep 1; open -n \"$CONNORS_MCP_RELAUNCH_PATH\""]
        try? process.run()
        NSApp.terminate(nil)
    }

    // MARK: Positioning

    private func place(_ panel: NSPanel, nextTo cgFrame: CGRect?) {
        let size = panel.frame.size
        let cocoaAnchor: CGRect? = cgFrame.map { frame in
            let mainHeight = ScreenGeometry.primaryHeight
            return CGRect(
                x: frame.minX, y: mainHeight - frame.maxY, width: frame.width,
                height: frame.height)
        }
        let screen =
            cocoaAnchor.flatMap { anchor in
                NSScreen.screens.first { $0.frame.intersects(anchor) }
            } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        var origin: CGPoint
        if let anchor = cocoaAnchor {
            let gap: CGFloat = 14
            if anchor.maxX + gap + size.width <= visible.maxX + 4 {
                origin = CGPoint(x: anchor.maxX + gap, y: anchor.maxY - size.height)
            } else if anchor.minX - gap - size.width >= visible.minX - 4 {
                origin = CGPoint(x: anchor.minX - gap - size.width, y: anchor.maxY - size.height)
            } else {
                origin = CGPoint(
                    x: visible.midX - size.width / 2,
                    y: min(anchor.minY - gap - size.height, visible.maxY - size.height - 12))
            }
        } else {
            origin = CGPoint(
                x: visible.maxX - size.width - 20, y: visible.maxY - size.height - 20)
        }

        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        panel.setFrameOrigin(origin)
    }

    private static func systemSettingsWindowFrame() -> CGRect? {
        guard
            let settings = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == "com.apple.systempreferences"
                    || $0.localizedName == "System Settings"
            }), !settings.isTerminated
        else { return nil }
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            ?? []
        return list.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == settings.processIdentifier,
                info[kCGWindowLayer as String] as? Int == 0,
                let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                bounds.width >= 400, bounds.height >= 300
            else { return nil }
            return bounds
        }.max { $0.width * $0.height < $1.width * $1.height }
    }
}

// MARK: - View

struct PermissionHelperView: View {
    let permission: ComputerPermission
    let appName: String
    let appURL: URL
    let icon: NSImage
    let onClose: () -> Void
    let onRestart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Turn on \(permission.title)")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Drag the app into System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }

            VStack(spacing: 8) {
                DraggableAppIcon(icon: icon, appURL: appURL, appName: appName)
                    .frame(width: 84, height: 84)
                Text("Drag the app icon into the list in System Settings")
                    .font(.system(size: 13, weight: .semibold))
                    .multilineTextAlignment(.center)
                Text("Or click + in System Settings and choose “\(appName)”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(OverlayPalette.attention.opacity(0.08)))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        OverlayPalette.attention.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))

            VStack(alignment: .leading, spacing: 8) {
                step(1, "In System Settings, open Privacy & Security → \(permission.title).")
                step(
                    2,
                    "Turn on the switch next to \(appName). If it is already listed and switched off, just turn it on."
                )
                if permission == .screenRecording {
                    step(
                        3,
                        "macOS may ask you to quit and reopen the app. If it doesn't, click Restart App below."
                    )
                } else {
                    step(
                        3,
                        "Return to the app. If it still says Needed after the switch is on, click Restart App below."
                    )
                }
            }

            HStack(spacing: 8) {
                Button("Open Privacy Settings") {
                    Permissions.openPane(permission)
                }
                Spacer()
                Button("Restart App") { onRestart() }
                Button("Done") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.small)
        }
        .padding(18)
        .frame(width: 380, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(String(number))
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(OverlayPalette.attention)
                .frame(width: 20, height: 20)
                .background(OverlayPalette.attention.opacity(0.14), in: Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Draggable app icon

struct DraggableAppIcon: NSViewRepresentable {
    let icon: NSImage
    let appURL: URL
    let appName: String

    func makeNSView(context: Context) -> DraggableIconView {
        let view = DraggableIconView()
        view.image = icon
        view.appURL = appURL
        view.imageScaling = .scaleProportionallyUpOrDown
        view.isEditable = false
        view.toolTip = "Drag \(appName) into System Settings"
        return view
    }

    func updateNSView(_ nsView: DraggableIconView, context: Context) {
        nsView.image = icon
        nsView.appURL = appURL
        nsView.toolTip = "Drag \(appName) into System Settings"
    }
}

final class DraggableIconView: NSImageView, NSDraggingSource {
    var appURL: URL = Bundle.main.bundleURL

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard FileManager.default.fileExists(atPath: appURL.path) else { return }
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        item.setDraggingFrame(bounds, contents: image ?? NSImage())
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}
