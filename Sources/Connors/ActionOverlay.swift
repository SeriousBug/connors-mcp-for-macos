import AppKit
import SwiftUI

enum OverlayPalette {
    static let colors: [Color] = [
        Color(red: 1.0, green: 0.55, blue: 0.0),
        Color(red: 0.25, green: 0.55, blue: 1.0),
        Color(red: 0.2, green: 0.75, blue: 0.45),
        Color(red: 0.7, green: 0.4, blue: 0.95),
        Color(red: 0.95, green: 0.35, blue: 0.6),
        Color(red: 0.1, green: 0.7, blue: 0.75),
    ]
    static let attention = Color(red: 1.0, green: 0.55, blue: 0.0)
    static let paused = Color(red: 0.25, green: 0.55, blue: 1.0)
}

/// One action's ghost cursor, highlight, and label, in the coordinates of its screen.
/// Adapted from Mersu's ActionOverlay.
struct Ghost: Identifiable, Equatable {
    var id: UUID
    var screen: CGDirectDisplayID
    var colorIndex: Int
    var name: String
    var label: String
    var cursor: CGPoint
    var highlight: CGRect?
    var labelPosition: CGPoint
    var visible: Bool
    var attached = false
    var coveredBy: String?
    var showsCursor = true

    var accent: Color { OverlayPalette.colors[colorIndex % OverlayPalette.colors.count] }
}

/// A window an agent is using, highlighted for a while after each access.
struct AppHighlightKey: Hashable {
    var chat: UUID
    var window: CGWindowID
}

struct AppHighlight: Identifiable, Equatable {
    var id: AppHighlightKey
    var screen: CGDirectDisplayID
    var colorIndex: Int
    var name: String
    var label: String
    /// In Accessibility coordinates local to `screen`.
    var rect: CGRect
    var attached: Bool

    var accent: Color { OverlayPalette.colors[colorIndex % OverlayPalette.colors.count] }
}

struct TakeoverMark: Identifiable, Equatable {
    var id: UUID
    var name: String
    var paused: Bool
}

@MainActor @Observable
final class OverlayModel {
    var ghosts: [UUID: Ghost] = [:]
    var appHighlights: [AppHighlightKey: AppHighlight] = [:]
    var takeover: TakeoverMark?
    var stopShortcut: String = EmergencyShortcut.defaultShortcut.displayString
}

/// Shows the user what an agent is about to do: a mock cursor that travels to the target,
/// a highlight around it, and a label, on a click-through panel above all windows. While
/// an agent has computer takeover, every screen gets a tinted border and a banner; when
/// the user pauses takeover, it switches to the paused color.
@MainActor
final class ActionOverlay {
    private let model = OverlayModel()
    private var panels: [CGDirectDisplayID: NSPanel] = [:]
    private var highlightPanels: [UUID: NSPanel] = [:]
    private var watchers: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: Int] = [:]
    private var colors: [UUID: Int] = [:]
    private var appHighlightPanels: [AppHighlightKey: NSPanel] = [:]
    private var appHighlightWatchers: [AppHighlightKey: Task<Void, Never>] = [:]
    private var appHighlightExpiries: [AppHighlightKey: Task<Void, Never>] = [:]

    /// How long an app window stays highlighted after the agent last used it.
    nonisolated static let appHighlightDuration: Duration = .seconds(30)

    /// Draws an action and returns once the mock cursor has had time to arrive.
    /// `frame` uses Accessibility coordinates (top-left of the main display).
    func show(
        chat: UUID, name: String, label: String, frame: CGRect?, fallback: CGRect?,
        window: SkyLight.Window?, pid: pid_t?, cursor: Bool = true
    ) async {
        if let window, let pid {
            touchApp(chat: chat, name: name, label: label, window: window, pid: pid)
        }
        generations[chat, default: 0] += 1
        let anchor = frame ?? fallback ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let screen = ScreenGeometry.screen(containing: CGPoint(x: anchor.midX, y: anchor.midY))
        let id = ScreenGeometry.id(of: screen)
        let area = ScreenGeometry.area(of: screen)
        let panel = panel(for: screen)
        let target = CGPoint(x: anchor.midX - area.minX, y: anchor.midY - area.minY)
        let local = frame.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) }
        let labelRect = local ?? CGRect(origin: target, size: .zero)
        let labelPosition = CGPoint(
            x: min(max(labelRect.midX, 160), max(160, area.width - 160)),
            y: labelRect.maxY + 28 > area.height - 20
                ? max(labelRect.minY - 28, 20) : labelRect.maxY + 28)

        let attachedWindow: CGWindowID? = {
            guard let window, let pid else { return nil }
            return Self.canAttach(to: window, pid: pid, screen: area) ? window.id : nil
        }()

        let previous = model.ghosts[chat]
        var ghost =
            previous
            ?? Ghost(
                id: chat, screen: id, colorIndex: color(for: chat), name: name, label: label,
                cursor: CGPoint(x: target.x - 140, y: target.y + 100), highlight: nil,
                labelPosition: labelPosition, visible: false)
        let arriving = previous == nil || previous?.visible == false || previous?.screen != id
        if arriving || ghost.attached != (attachedWindow != nil) {
            ghost.highlight = nil
        }
        if arriving {
            ghost.screen = id
            ghost.cursor = CGPoint(x: target.x - 140, y: target.y + 100)
            ghost.visible = false
            withTransaction(Transaction(animation: nil)) { model.ghosts[chat] = ghost }
            panel.orderFrontRegardless()
        } else if ghost.highlight == nil {
            withTransaction(Transaction(animation: nil)) { model.ghosts[chat] = ghost }
        }
        if let attachedWindow {
            attach(chat, to: attachedWindow, screen: screen, over: anchor)
        } else {
            detach(chat)
        }
        if arriving {
            try? await Task.sleep(for: .milliseconds(50))
        }
        ghost.name = name
        ghost.label = label
        ghost.cursor = target
        ghost.highlight = local
        ghost.labelPosition = labelPosition
        ghost.visible = true
        ghost.showsCursor = cursor
        ghost.attached = attachedWindow != nil
        ghost.coveredBy = attachedWindow.flatMap { Self.coveringApp(in: Self.windows(above: $0), over: anchor) }
        model.ghosts[chat] = ghost
        try? await Task.sleep(for: .milliseconds(arriving ? 450 : 350))
    }

    /// Highlights an app window and keeps it highlighted for `duration`, refreshing the
    /// deadline each time the same client uses the same window again.
    func touchApp(
        chat: UUID, name: String, label: String, window: SkyLight.Window, pid: pid_t,
        duration: Duration = ActionOverlay.appHighlightDuration
    ) {
        guard let info = Self.info(of: window.id),
            info[kCGWindowOwnerPID as String] as? pid_t == pid
        else { return }
        if (info[kCGWindowIsOnscreen as String] as? Bool) == false { return }
        let frame = Self.bounds(of: info) ?? window.frame
        let screen = ScreenGeometry.screen(containing: CGPoint(x: frame.midX, y: frame.midY))
        let screenID = ScreenGeometry.id(of: screen)
        let area = ScreenGeometry.area(of: screen)
        let key = AppHighlightKey(chat: chat, window: window.id)
        let attached = Self.canAttach(
            to: SkyLight.Window(id: window.id, frame: frame), pid: pid, screen: area)
        let highlight = AppHighlight(
            id: key, screen: screenID, colorIndex: color(for: chat), name: name, label: label,
            rect: frame.offsetBy(dx: -area.minX, dy: -area.minY), attached: attached)
        model.appHighlights[key] = highlight
        if attached {
            let panel = appHighlightPanel(for: key, screen: screen)
            panel.order(.above, relativeTo: Int(window.id))
            watchAppHighlight(key, window: window.id, panel: panel)
        } else {
            appHighlightWatchers.removeValue(forKey: key)?.cancel()
            appHighlightPanels.removeValue(forKey: key)?.orderOut(nil)
            panel(for: screen).orderFrontRegardless()
        }
        appHighlightExpiries[key]?.cancel()
        appHighlightExpiries[key] = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            self.removeAppHighlight(key)
        }
    }

    /// Fades a ghost out after a moment unless it acts again before then.
    func finish(chat: UUID, after delay: Duration = .milliseconds(500)) {
        let current = generations[chat, default: 0]
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, current == self.generations[chat] else { return }
            self.hideGhost(chat: chat)
        }
    }

    /// Hides just the action ghost, leaving app highlights to expire on their own.
    func hideGhost(chat: UUID) {
        generations[chat, default: 0] += 1
        model.ghosts[chat]?.visible = false
        watchers.removeValue(forKey: chat)?.cancel()
        let current = generations[chat, default: 0]
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, current == self.generations[chat] else { return }
            self.model.ghosts[chat] = nil
            self.releaseColorIfIdle(chat: chat)
            self.detach(chat)
            self.closeIdlePanels()
        }
    }

    /// Clears everything shown for a client, including its app highlights.
    func hide(chat: UUID) {
        hideGhost(chat: chat)
        clearAppHighlights(chat: chat)
    }

    /// Marks every screen while a client has computer takeover.
    func showTakeover(chat: UUID, name: String) {
        model.takeover = TakeoverMark(id: chat, name: name, paused: false)
        for screen in NSScreen.screens {
            panel(for: screen).orderFrontRegardless()
        }
    }

    func setStopShortcut(_ shortcut: String) {
        model.stopShortcut = shortcut
    }

    func setTakeoverPaused(_ paused: Bool) {
        guard var takeover = model.takeover else { return }
        takeover.paused = paused
        model.takeover = takeover
    }

    func hideTakeover() {
        model.takeover = nil
        closeIdlePanels()
    }

    /// Stops everything: removes ghosts, app highlights, takeover marks, and closes
    /// panels. Used on emergency stop and app termination.
    func hideEverything() {
        for chat in Array(model.ghosts.keys) {
            generations[chat, default: 0] += 1
            watchers.removeValue(forKey: chat)?.cancel()
            detach(chat)
            colors[chat] = nil
        }
        model.ghosts.removeAll()
        for task in appHighlightExpiries.values { task.cancel() }
        for task in appHighlightWatchers.values { task.cancel() }
        appHighlightExpiries.removeAll()
        appHighlightWatchers.removeAll()
        model.appHighlights.removeAll()
        model.takeover = nil
        for panel in panels.values {
            panel.orderOut(nil)
        }
        for panel in highlightPanels.values {
            panel.orderOut(nil)
        }
        highlightPanels.removeAll()
        for panel in appHighlightPanels.values {
            panel.orderOut(nil)
        }
        appHighlightPanels.removeAll()
    }

    private func clearAppHighlights(chat: UUID) {
        for key in Array(model.appHighlights.keys) where key.chat == chat {
            appHighlightExpiries.removeValue(forKey: key)?.cancel()
            appHighlightWatchers.removeValue(forKey: key)?.cancel()
            appHighlightPanels.removeValue(forKey: key)?.orderOut(nil)
            model.appHighlights.removeValue(forKey: key)
        }
        releaseColorIfIdle(chat: chat)
        closeIdlePanels()
    }

    private func removeAppHighlight(_ key: AppHighlightKey) {
        appHighlightExpiries.removeValue(forKey: key)?.cancel()
        appHighlightWatchers.removeValue(forKey: key)?.cancel()
        appHighlightPanels.removeValue(forKey: key)?.orderOut(nil)
        model.appHighlights.removeValue(forKey: key)
        releaseColorIfIdle(chat: key.chat)
        closeIdlePanels()
    }

    private func releaseColorIfIdle(chat: UUID) {
        guard model.ghosts[chat] == nil,
            !model.appHighlights.keys.contains(where: { $0.chat == chat })
        else { return }
        colors[chat] = nil
    }

    private func watchAppHighlight(_ key: AppHighlightKey, window: CGWindowID, panel: NSPanel) {
        appHighlightWatchers[key]?.cancel()
        appHighlightWatchers[key] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                guard var highlight = self.model.appHighlights[key] else { return }
                guard let info = Self.info(of: window),
                    (info[kCGWindowIsOnscreen as String] as? Bool) != false
                else {
                    self.removeAppHighlight(key)
                    return
                }
                let above = Self.windows(above: window)
                if !above.contains(where: {
                    $0[kCGWindowNumber as String] as? Int == panel.windowNumber
                }) {
                    panel.order(.above, relativeTo: Int(window))
                }
                guard let frame = Self.bounds(of: info) else { continue }
                let screen = ScreenGeometry.screen(
                    containing: CGPoint(x: frame.midX, y: frame.midY))
                let screenID = ScreenGeometry.id(of: screen)
                let area = ScreenGeometry.area(of: screen)
                let rect = frame.offsetBy(dx: -area.minX, dy: -area.minY)
                if highlight.rect != rect || highlight.screen != screenID {
                    if panel.frame != screen.frame {
                        panel.setFrame(screen.frame, display: true)
                    }
                    highlight.rect = rect
                    highlight.screen = screenID
                    self.model.appHighlights[key] = highlight
                }
            }
        }
    }

    private func attach(_ chat: UUID, to window: CGWindowID, screen: NSScreen, over target: CGRect) {
        let panel = highlightPanel(for: chat, screen: screen)
        panel.order(.above, relativeTo: Int(window))
        watchers[chat]?.cancel()
        watchers[chat] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                let above = Self.windows(above: window)
                guard Self.info(of: window) != nil else {
                    self.detach(chat)
                    self.model.ghosts[chat]?.attached = false
                    self.model.ghosts[chat]?.coveredBy = nil
                    return
                }
                if !above.contains(where: { $0[kCGWindowNumber as String] as? Int == panel.windowNumber })
                {
                    panel.order(.above, relativeTo: Int(window))
                }
                let covering = Self.coveringApp(in: above, over: target)
                if self.model.ghosts[chat]?.coveredBy != covering {
                    self.model.ghosts[chat]?.coveredBy = covering
                }
            }
        }
    }

    private func detach(_ chat: UUID) {
        watchers.removeValue(forKey: chat)?.cancel()
        highlightPanels.removeValue(forKey: chat)?.orderOut(nil)
    }

    private func color(for chat: UUID) -> Int {
        let used = Set(
            model.ghosts.values.filter { $0.id != chat }.map(\.colorIndex)
                + model.appHighlights.values.filter { $0.id.chat != chat }.map(\.colorIndex))
        if let kept = colors[chat], !used.contains(kept) { return kept }
        let index =
            (0..<OverlayPalette.colors.count).first { !used.contains($0) }
            ?? (model.ghosts.count + model.appHighlights.count) % OverlayPalette.colors.count
        colors[chat] = index
        return index
    }

    private func closeIdlePanels() {
        guard model.takeover == nil else { return }
        let active = Set(model.ghosts.values.map(\.screen))
            .union(model.appHighlights.values.map(\.screen))
        for (id, panel) in panels where !active.contains(id) {
            panel.orderOut(nil)
        }
    }

    private func panel(for screen: NSScreen) -> NSPanel {
        let id = ScreenGeometry.id(of: screen)
        if let panel = panels[id] {
            if panel.frame != screen.frame {
                panel.setFrame(screen.frame, display: true)
            }
            return panel
        }
        let panel = Self.makePanel(
            level: .screenSaver,
            content: OverlayView(model: model, screen: id, screenArea: ScreenGeometry.area(of: screen)))
        panel.setFrame(screen.frame, display: true)
        panels[id] = panel
        return panel
    }

    private func highlightPanel(for chat: UUID, screen: NSScreen) -> NSPanel {
        let panel =
            highlightPanels[chat]
            ?? Self.makePanel(
                level: .normal, content: HighlightOverlayView(model: model, chat: chat))
        if panel.frame != screen.frame {
            panel.setFrame(screen.frame, display: true)
        }
        highlightPanels[chat] = panel
        return panel
    }

    private func appHighlightPanel(for key: AppHighlightKey, screen: NSScreen) -> NSPanel {
        let panel =
            appHighlightPanels[key]
            ?? Self.makePanel(
                level: .normal, content: AppHighlightOverlayView(model: model, key: key))
        if panel.frame != screen.frame {
            panel.setFrame(screen.frame, display: true)
        }
        appHighlightPanels[key] = panel
        return panel
    }

    private static func makePanel(level: NSWindow.Level, content: some View) -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = level
        panel.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
        ]
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: content)
        return panel
    }

    // MARK: Window queries

    private static func canAttach(to window: SkyLight.Window, pid: pid_t, screen: CGRect) -> Bool {
        guard let info = info(of: window.id),
            info[kCGWindowOwnerPID as String] as? pid_t == pid,
            info[kCGWindowLayer as String] as? Int == 0,
            let bounds = bounds(of: info)
        else { return false }
        let moved =
            abs(bounds.minX - window.frame.minX) > 2 || abs(bounds.minY - window.frame.minY) > 2
            || abs(bounds.width - window.frame.width) > 2
            || abs(bounds.height - window.frame.height) > 2
        return !moved && bounds != screen
    }

    private static func info(of window: CGWindowID) -> [String: Any]? {
        let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]]
            ?? []
        return list.first { $0[kCGWindowNumber as String] as? CGWindowID == window }
    }

    private static func windows(above window: CGWindowID) -> [[String: Any]] {
        CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, window) as? [[String: Any]] ?? []
    }

    private static func coveringApp(in windows: [[String: Any]], over target: CGRect) -> String? {
        let own = ProcessInfo.processInfo.processIdentifier
        let menuBar = Int(CGWindowLevelForKey(.mainMenuWindow))
        for info in windows {
            guard info[kCGWindowOwnerPID as String] as? pid_t != own,
                let layer = info[kCGWindowLayer as String] as? Int, (0..<menuBar).contains(layer),
                (info[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                let bounds = bounds(of: info),
                !bounds.intersection(target).isEmpty
            else { continue }
            return info[kCGWindowOwnerName as String] as? String
        }
        return nil
    }

    private static func bounds(of info: [String: Any]) -> CGRect? {
        (info[kCGWindowBounds as String] as? NSDictionary).flatMap {
            CGRect(dictionaryRepresentation: $0 as CFDictionary)
        }
    }
}

// MARK: - Views

struct OverlayView: View {
    var model: OverlayModel
    var screen: CGDirectDisplayID
    var screenArea: CGRect

    var body: some View {
        let ghosts = model.ghosts.values.sorted { $0.id.uuidString < $1.id.uuidString }
        let highlights = model.appHighlights.values
            .filter { $0.screen == screen && !$0.attached }
            .sorted { $0.id.window < $1.id.window }
        let several = ghosts.count > 1
        ZStack(alignment: .topLeading) {
            ForEach(highlights) { highlight in
                AppHighlightView(highlight: highlight)
            }
            ForEach(ghosts.filter { $0.screen == screen }) { ghost in
                GhostView(ghost: ghost, showsName: several)
            }
            if let takeover = model.takeover {
                TakeoverView(takeover: takeover, stopShortcut: model.stopShortcut)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeOut(duration: 0.2), value: model.takeover)
    }
}

private struct TakeoverView: View {
    var takeover: TakeoverMark
    var stopShortcut: String

    private var who: String {
        takeover.name.isEmpty ? "An agent" : "“\(takeover.name)”"
    }

    private var accent: Color {
        takeover.paused ? OverlayPalette.paused : OverlayPalette.attention
    }

    var body: some View {
        GeometryReader { geometry in
            let radius = max(geometry.size.width, geometry.size.height) / 2
            ZStack {
                accent.opacity(takeover.paused ? 0.05 : 0.07)
                RadialGradient(
                    colors: [.clear, accent.opacity(takeover.paused ? 0.14 : 0.22)], center: .center,
                    startRadius: radius * 0.45, endRadius: radius * 1.15)
                Rectangle()
                    .strokeBorder(accent, lineWidth: 5)
                if !takeover.paused {
                    VStack(spacing: 3) {
                        HStack(spacing: 8) {
                            Image(systemName: "hand.raised.fill")
                            Text("\(who) is controlling your Mac")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        Text("Move the mouse or press a key to pause · Press \(stopShortcut) to stop")
                            .font(.system(size: 13))
                            .opacity(0.92)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
                    .padding(.top, 44)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
    }
}

struct HighlightOverlayView: View {
    var model: OverlayModel
    var chat: UUID

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let ghost = model.ghosts[chat], ghost.attached {
                HighlightView(ghost: ghost)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct AppHighlightOverlayView: View {
    var model: OverlayModel
    var key: AppHighlightKey

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let highlight = model.appHighlights[key], highlight.attached {
                AppHighlightView(highlight: highlight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct AppHighlightView: View {
    var highlight: AppHighlight

    private var text: String {
        let label = highlight.label.count > 60
            ? String(highlight.label.prefix(60)) + "…" : highlight.label
        return highlight.name.isEmpty ? label : "\(highlight.name) · \(label)"
    }

    var body: some View {
        let rect = highlight.rect
        ZStack(alignment: .topLeading) {
            if rect.width > 2, rect.height > 2 {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(highlight.accent, lineWidth: 3)
                    .background(
                        highlight.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8)
                    )
                    .shadow(color: highlight.accent.opacity(0.6), radius: 8)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(highlight.accent, in: .capsule)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 1)
                    .fixedSize()
                    .offset(
                        x: rect.minX + 10,
                        y: rect.minY > 36 ? rect.minY - 22 : rect.minY + 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.smooth(duration: 0.3), value: rect)
    }
}

private struct HighlightView: View {
    var ghost: Ghost

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let rect = ghost.highlight, rect.width > 2, rect.height > 2 {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(ghost.accent, lineWidth: 3)
                    .background(ghost.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    .shadow(color: ghost.accent.opacity(0.6), radius: 8)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(ghost.visible ? 1 : 0)
        .animation(.smooth(duration: 0.3), value: ghost.highlight)
        .animation(.easeOut(duration: 0.25), value: ghost.visible)
    }
}

private struct GhostView: View {
    var ghost: Ghost
    var showsName: Bool

    private var text: String {
        let label = ghost.coveredBy.map { "\(ghost.label) (behind \($0))" } ?? ghost.label
        return showsName && !ghost.name.isEmpty
            ? "\(Self.clip(ghost.name)) · \(label)" : label
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if !ghost.attached {
                HighlightView(ghost: ghost)
            }
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ghost.accent, in: .capsule)
                .frame(maxWidth: 360)
                .shadow(color: .black.opacity(0.3), radius: 4, y: 1)
                .position(ghost.labelPosition)
            if ghost.showsCursor {
                Image(systemName: "cursorarrow")
                    .font(.system(size: 26))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ghost.accent)
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .position(x: ghost.cursor.x + 9, y: ghost.cursor.y + 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(ghost.visible ? 1 : 0)
        .animation(.smooth(duration: 0.45), value: ghost.cursor)
        .animation(.smooth(duration: 0.3), value: ghost.labelPosition)
        .animation(.easeOut(duration: 0.25), value: ghost.visible)
    }

    private static func clip(_ name: String) -> String {
        name.count > 24 ? String(name.prefix(24)) + "…" : name
    }
}
