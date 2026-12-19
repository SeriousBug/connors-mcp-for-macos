import AppKit
import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable {
    case dashboard
    case connections
    case apps
    case activity
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .connections: return "Connections"
        case .apps: return "Apps & Access"
        case .activity: return "Activity"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .connections: return "person.2"
        case .apps: return "app.badge.checkmark"
        case .activity: return "list.bullet.rectangle"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var control: ControlCenter
    let onRestartServer: (Int) -> Void
    let onStopServer: () -> Void

    @State private var selection: SidebarSection = .dashboard

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                SidebarView(control: control, selection: $selection)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
            .frame(minWidth: 880, minHeight: 580)

            if let request = control.pendingAuthorizations.first {
                ZStack {
                    Color.black.opacity(0.42)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {}
                    AuthorizationCard(
                        request: request,
                        onApprove: {
                            Task { await control.resolveAuthorization(id: request.id, approved: true) }
                        },
                        onDeny: {
                            Task { await control.resolveAuthorization(id: request.id, approved: false) }
                        }
                    )
                    .id(request.id)
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            control.refreshPermissions()
            Task { await control.refreshClients() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            control.refreshPermissions()
            Task { await control.refreshClients() }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .dashboard:
            DashboardView(
                control: control,
                openSettings: { selection = .settings })
        case .connections:
            ConnectionsView(control: control)
        case .apps:
            AppsView(control: control)
        case .activity:
            ActivityView(control: control)
        case .settings:
            SettingsView(
                control: control, onRestartServer: onRestartServer,
                onStopServer: onStopServer)
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var control: ControlCenter
    @Binding var selection: SidebarSection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "cursorarrow.rays")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(OverlayPalette.attention)
                    .frame(width: 34, height: 34)
                    .background(
                        OverlayPalette.attention.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppInfo.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Computer use MCP")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 16)

            VStack(spacing: 4) {
                ForEach(SidebarSection.allCases) { section in
                    sidebarButton(section)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 16)

            VStack(alignment: .leading, spacing: 10) {
                Divider()
                serverStatus
                if control.takeover.isEngaged {
                    Button {
                        control.stopComputerUseFromUser()
                    } label: {
                        Label("End Computer Takeover", systemImage: "stop.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .controlSize(.small)
                }
                if control.emergencyStopped {
                    Button {
                        control.resumeAfterEmergencyStop()
                    } label: {
                        Label("Resume Computer Control", systemImage: "play.fill")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                } else {
                    Button {
                        control.emergencyStop()
                    } label: {
                        Label("Stop All Computer Control", systemImage: "hand.raised.fill")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
                Text("Press \(control.emergencyShortcut.displayString) anywhere to cut off all computer control immediately.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
        }
        .frame(width: 230)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func badge(for section: SidebarSection) -> Int {
        switch section {
        case .dashboard: return control.pendingAuthorizations.count
        case .connections: return control.clients.count
        case .apps: return control.grants.count
        case .activity, .settings: return 0
        }
    }

    private func sidebarButton(_ section: SidebarSection) -> some View {
        let selected = selection == section
        let count = badge(for: section)
        return Button {
            selection = section
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.icon)
                    .frame(width: 18)
                Text(section.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
                if count > 0 {
                    Text(String(count))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                }
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var serverStatus: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                Text("MCP server")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(control.serverStatus.label)
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusColor: Color {
        switch control.serverStatus {
        case .running: return .green
        case .starting: return .orange
        case .stopped: return .secondary
        case .failed: return .red
        }
    }
}

// MARK: - Dashboard

struct DashboardView: View {
    @ObservedObject var control: ControlCenter
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if control.emergencyStopped {
                    emergencyBanner
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Dashboard")
                        .font(.system(size: 28, weight: .bold))
                    Text(
                        "An MCP server that lets approved agents control your Mac — with your consent, in plain sight."
                    )
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                }

                serverCard
                takeoverCard
                permissionsCard
                howItWorksCard
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emergencyBanner: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 26))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text("Emergency stop is active")
                    .font(.system(size: 15, weight: .semibold))
                Text(
                    "All computer control is cut off and every app grant was revoked. Agents cannot control anything until you resume."
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Resume Computer Control") {
                control.resumeAfterEmergencyStop()
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
        }
        .card()
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.red.opacity(0.5), lineWidth: 1.5))
    }

    private var serverCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(serverColor)
                    .frame(width: 11, height: 11)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 5) {
                    Text("MCP server")
                        .font(.headline)
                    switch control.serverStatus {
                    case .running(let port):
                        Text("Listening on localhost only. OAuth approval is required for every new client.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text(verbatim: "http://127.0.0.1:\(port)/mcp")
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                            CopyButton(text: "http://127.0.0.1:\(port)/mcp")
                        }
                    case .starting:
                        Text("Starting the local MCP server…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    case .stopped:
                        Text("The server is stopped. Start it again from Settings → MCP server.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    case .failed(let message):
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Change the port in Settings to retry.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Settings…") { openSettings() }
            }
        }
        .card()
    }

    private var serverColor: Color {
        switch control.serverStatus {
        case .running: return .green
        case .starting: return .orange
        case .stopped: return .secondary
        case .failed: return .red
        }
    }

    private var takeoverCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: takeoverIcon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(takeoverColor)
                    .frame(width: 38, height: 38)
                    .background(takeoverColor.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text("Computer takeover")
                        .font(.headline)
                    Text(control.takeover.summary)
                        .font(.system(size: 13, weight: .medium))
                    takeoverDescription
                }
                Spacer()
                if control.takeover.isEngaged {
                    Button("End Takeover") {
                        control.stopComputerUseFromUser()
                    }
                    .tint(.red)
                }
            }
        }
        .card()
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    control.takeover.isEngaged ? takeoverColor.opacity(0.5) : Color.clear,
                    lineWidth: 1.5))
    }

    @ViewBuilder
    private var takeoverDescription: some View {
        switch control.takeover {
        case .idle:
            Text(
                "Agents can drive most apps through accessibility without touching your real mouse or keyboard. When an app can't be driven that way, the agent must ask to take over the whole computer."
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        case .awaitingConsent:
            Text("A full-screen approval prompt is waiting for your answer.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case .active:
            Text(
                "Move the mouse, click, type, or scroll to pause it. Press \(control.emergencyShortcut.displayString) to cut off all computer control immediately."
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        case .paused:
            Text(
                "A banner on screen is asking whether to keep going or stop. Nothing happens until you choose. Pressing \(control.emergencyShortcut.displayString) still cuts off control immediately."
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var takeoverIcon: String {
        switch control.takeover {
        case .idle: return "hand.raised.slash"
        case .awaitingConsent: return "questionmark.circle"
        case .active: return "hand.raised.fill"
        case .paused: return "pause.circle.fill"
        }
    }

    private var takeoverColor: Color {
        switch control.takeover {
        case .idle: return .secondary
        case .awaitingConsent, .active: return OverlayPalette.attention
        case .paused: return OverlayPalette.paused
        }
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Permissions")
                    .font(.headline)
                Spacer()
                Text(verbatim: "\(grantedPermissionCount) of 3 granted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(ComputerPermission.allCases) { permission in
                permissionRow(permission)
                if permission != ComputerPermission.allCases.last {
                    Divider()
                }
            }
            if !control.permissions.screenRecording {
                Text(
                    "After granting Screen Recording, macOS may ask you to restart \(AppInfo.displayName)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    private var grantedPermissionCount: Int {
        ComputerPermission.allCases.filter { control.permissions.isGranted($0) }.count
    }

    private func permissionRow(_ permission: ComputerPermission) -> some View {
        let granted = control.permissions.isGranted(permission)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(granted ? Color.green : OverlayPalette.attention)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(permission.title)
                        .font(.system(size: 13, weight: .semibold))
                    if granted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text("Needed")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(OverlayPalette.attention)
                    }
                }
                Text(permission.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(granted ? "Settings…" : "Grant…") {
                control.requestPermission(permission)
            }
            .controlSize(.small)
        }
    }

    private var howItWorksCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How it protects you")
                .font(.headline)
            stepRow(
                "1", "Approve the connection",
                "Point an MCP client at http://127.0.0.1:\(String(control.port))/mcp. It discovers OAuth and asks you to approve the connection here before it can call any tool."
            )
            stepRow(
                "2", "Approve each app",
                "The first time an agent touches an app, an overlay dims that app and asks you to allow access. Sensitive apps like Terminal and password managers require an extra confirmation."
            )
            stepRow(
                "3", "Watch every action",
                "A mock cursor travels to the target, highlights it, and waits \(String(format: "%.2f", control.actionDelay)) seconds before acting. You can change the delay between 0.1 and 2 seconds in Settings."
            )
            stepRow(
                "4", "Takeover asks separately",
                "Some apps can't be driven by accessibility. Full takeover of the real mouse and keyboard has its own prompt. If you move the mouse or use the keyboard, takeover pauses and asks whether to stop or keep going."
            )
            stepRow(
                "5", "Press \(control.emergencyShortcut.displayString) to cut off",
                "Press \(control.emergencyShortcut.displayString) anywhere on your Mac to immediately stop all computer control and revoke app access. You can also use Stop All Computer Control, and change the shortcut in Settings."
            )
        }
        .card()
    }

    private func stepRow(_ number: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(OverlayPalette.attention)
                .frame(width: 24, height: 24)
                .background(OverlayPalette.attention.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Connections

struct ConnectionsView: View {
    @ObservedObject var control: ControlCenter
    @State private var confirmDisconnectAll = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(
                    "Connections",
                    "Approved OAuth clients that can call this MCP server. Every client must be approved here before it can use any tool."
                )

                if let request = control.pendingAuthorizations.first {
                    HStack(spacing: 10) {
                        Image(systemName: "link.circle.fill")
                            .foregroundStyle(OverlayPalette.attention)
                        Text("“\(request.clientName)” is waiting for connection approval.")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .card(padding: 14)
                }

                if control.clients.isEmpty {
                    emptyCard(
                        icon: "person.2.slash",
                        title: "No approved clients yet",
                        message:
                            "Connect an MCP client to http://127.0.0.1:\(String(control.port))/mcp. It will open an approval prompt here."
                    )
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(control.clients) { client in
                            clientCard(client)
                            if client.id != control.clients.last?.id {
                                Divider()
                            }
                        }
                    }
                    .card()

                    HStack {
                        Spacer()
                        Button("Disconnect All", role: .destructive) {
                            confirmDisconnectAll = true
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            "Disconnect all clients?", isPresented: $confirmDisconnectAll
        ) {
            Button("Disconnect All", role: .destructive) {
                Task { await control.revokeAllConnections() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This revokes every OAuth token and app access grant. Clients will need to ask for approval again."
            )
        }
    }

    private func clientCard(_ client: ConnectedClientInfo) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(client.clientName)
                    .font(.system(size: 15, weight: .semibold))
                Text(client.clientID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack(spacing: 12) {
                    Label("\(client.activeTokens) active token\(client.activeTokens == 1 ? "" : "s")", systemImage: "key")
                    if let used = client.lastUsedAt {
                        Label("Last used \(used.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock")
                    } else {
                        Label("Approved \(client.createdAt.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !client.scopes.isEmpty {
                    Text("Scopes: \(client.scopes.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Disconnect", role: .destructive) {
                Task { await control.disconnectClient(client.clientID) }
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Apps & Access

struct AppsView: View {
    @ObservedObject var control: ControlCenter
    @State private var confirmRevokeAll = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(
                    "Apps & Access",
                    "Apps each client may control. Access is granted the first time an agent tries to use an app, and resets when \(AppInfo.displayName) quits or you revoke it."
                )

                if control.grants.isEmpty {
                    emptyCard(
                        icon: "app.badge.checkmark",
                        title: "No app access granted yet",
                        message:
                            "When an agent first tries to read or interact with an app, an overlay will appear over that app and ask for your approval."
                    )
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(control.grants) { grant in
                            grantRow(grant)
                            if grant.id != control.grants.last?.id {
                                Divider()
                            }
                        }
                    }
                    .card()

                    HStack {
                        Spacer()
                        Button("Revoke All", role: .destructive) {
                            confirmRevokeAll = true
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("Revoke all app access?", isPresented: $confirmRevokeAll) {
            Button("Revoke All", role: .destructive) {
                control.revokeAllGrants()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Agents will have to ask again before touching any app. Any active computer takeover will also end."
            )
        }
    }

    private func grantRow(_ grant: AppGrant) -> some View {
        HStack(alignment: .center, spacing: 14) {
            appIcon(for: grant.bundleID)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(grant.appName)
                        .font(.system(size: 15, weight: .semibold))
                    if ControlPolicy.sensitive.contains(grant.bundleID) {
                        Label("Sensitive", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
                Text(grant.bundleID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text("Allowed for \(grant.clientName)")
                    Text("·")
                    Text("Granted \(grant.grantedAt.formatted(date: .abbreviated, time: .shortened))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Revoke", role: .destructive) {
                control.revokeGrant(id: grant.id)
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private func appIcon(for bundleID: String) -> some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .interpolation(.high)
                .frame(width: 38, height: 38)
        } else {
            Image(systemName: "app.fill")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
                .frame(width: 38, height: 38)
        }
    }
}

// MARK: - Activity

struct ActivityView: View {
    @ObservedObject var control: ControlCenter

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    header(
                        "Activity",
                        "Tool calls, connection approvals, pauses, stops, and revocations, newest first."
                    )
                    Spacer()
                    Button("Clear") { control.clearActivity() }
                        .disabled(control.activity.isEmpty)
                }

                if control.activity.isEmpty {
                    emptyCard(
                        icon: "list.bullet.rectangle",
                        title: "No activity yet",
                        message: "Tool calls and safety events will show up here."
                    )
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(control.activity.enumerated()), id: \.element.id) { index, entry in
                            ActivityRow(entry: entry)
                            if index < control.activity.count - 1 {
                                Divider()
                            }
                        }
                    }
                    .card(padding: 6)
                }
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ActivityRow: View {
    let entry: ActivityEntry

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.summary)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(entry.clientName)
                        .fontWeight(.medium)
                    Text("·")
                    Text(entry.tool)
                        .font(.system(size: 11, design: .monospaced))
                    if let app = entry.appName, !app.isEmpty {
                        Text("·")
                        Text(app)
                    }
                    Text("·")
                    Text(entry.date.formatted(date: .abbreviated, time: .standard))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private var icon: String {
        switch entry.outcome {
        case .ok: return "checkmark.circle.fill"
        case .denied: return "hand.raised.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch entry.outcome {
        case .ok: return .green
        case .denied: return .red
        case .error: return .orange
        case .info: return .blue
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var control: ControlCenter
    let onRestartServer: (Int) -> Void
    let onStopServer: () -> Void

    @State private var portText = ""
    @State private var portError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header("Settings", "Server, safety, permissions, and about.")

                serverSettings
                safetySettings
                permissionsSettings
                aboutSettings
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { portText = String(control.port) }
        .onChange(of: control.port) { _, newValue in
            portText = String(newValue)
        }
    }

    private var serverSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MCP server")
                .font(.headline)
            HStack(spacing: 10) {
                Text("Port")
                TextField("Port", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 88)
                Button {
                    guard let port = Int(portText), (1...65535).contains(port) else {
                        portError = "Enter a port between 1 and 65535."
                        return
                    }
                    portError = nil
                    onRestartServer(port)
                } label: {
                    Text(serverActionTitle)
                        .frame(width: 112)
                }
                Button {
                    onStopServer()
                } label: {
                    Text("Stop Server")
                        .frame(width: 112)
                }
                .disabled(!canStopServer)
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(control.serverStatus.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let portError {
                Text(portError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                Text(verbatim: "MCP URL: http://127.0.0.1:\(control.port)/mcp")
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                CopyButton(text: "http://127.0.0.1:\(control.port)/mcp")
            }
            Text(
                "The server binds to 127.0.0.1 only. Changing the port changes the OAuth issuer and audience, so existing clients are disconnected and must approve the connection again."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .card()
    }

    private var statusColor: Color {
        switch control.serverStatus {
        case .running: return .green
        case .starting: return .orange
        case .stopped: return .secondary
        case .failed: return .red
        }
    }

    private var canStopServer: Bool {
        switch control.serverStatus {
        case .running, .starting: return true
        default: return false
        }
    }

    private var serverActionTitle: String {
        switch control.serverStatus {
        case .running, .starting: return "Restart Server"
        default: return "Start Server"
        }
    }

    private var safetySettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Safety")
                .font(.headline)
            HStack {
                Text("Delay before actions")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Text(String(format: "%.2f s", control.actionDelay))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(OverlayPalette.attention)
            }
            Slider(
                value: Binding(
                    get: { control.actionDelay },
                    set: { control.updateActionDelay($0) }),
                in: SettingsKey.minimumActionDelay...SettingsKey.maximumActionDelay,
                step: 0.05
            )
            HStack {
                Text(verbatim: "\(String(format: "%.2f", SettingsKey.minimumActionDelay)) s")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: "\(String(format: "%.2f", SettingsKey.maximumActionDelay)) s")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(
                "Before every click, type, key press, scroll, hover, drag, or menu choice, \(AppInfo.displayName) animates the mock cursor to the target and then waits this long. That gives you time to see what is about to happen and press \(control.emergencyShortcut.displayString) or touch the mouse or keyboard."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stop all computer control shortcut")
                        .font(.system(size: 13, weight: .medium))
                    Text(
                        "Click the shortcut box, then press the key combination you want. At least one modifier key (⌘, ⌥, ⌃, or ⇧) is required, except for function keys. Works anywhere while Input Monitoring is granted."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                ShortcutRecorderView(
                    shortcut: control.emergencyShortcut,
                    onRecord: { control.updateEmergencyShortcut($0) })
            }
        }
        .card()
    }

    private var permissionsSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Permissions")
                .font(.headline)
            ForEach(ComputerPermission.allCases) { permission in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: permission.icon)
                        .foregroundStyle(
                            control.permissions.isGranted(permission)
                                ? Color.green : OverlayPalette.attention
                        )
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(permission.title)
                            .font(.system(size: 13, weight: .semibold))
                        Text(permission.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(control.permissions.isGranted(permission) ? "Settings…" : "Grant…") {
                        control.requestPermission(permission)
                    }
                    .controlSize(.small)
                }
                if permission != ComputerPermission.allCases.last {
                    Divider()
                }
            }
        }
        .card()
    }

    private var aboutSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("About")
                .font(.headline)
            Text(verbatim: "\(AppInfo.displayName) \(AppInfo.version)")
                .font(.system(size: 13, weight: .medium))
            Text(
                "A local MCP server for controlling your Mac with explicit user approval, visible actions, pausable takeover, and a configurable stop-all-control shortcut. Computer-use techniques are adapted from Mersu."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text(verbatim: "OAuth issuer: http://127.0.0.1:\(control.port)")
                Text("·")
                Text(verbatim: "MCP: http://127.0.0.1:\(control.port)/mcp")
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
        .card()
    }
}

// MARK: - Authorization approval

struct AuthorizationCard: View {
    let request: PendingAuthorization
    let onApprove: () -> Void
    let onDeny: () -> Void

    @State private var submitted = false

    private var redirectDescription: String {
        guard let components = URLComponents(string: request.redirectURI) else {
            return request.redirectURI
        }
        if let host = components.host, !host.isEmpty {
            return "\(host)\(components.port.map { ":\($0)" } ?? "")"
        }
        if let scheme = components.scheme {
            return "\(scheme) callback"
        }
        return request.redirectURI
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(OverlayPalette.attention)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Connection request")
                        .font(.system(size: 19, weight: .semibold))
                    Text("“\(request.clientName)” wants to connect to \(AppInfo.displayName).")
                        .font(.system(size: 14))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(
                "Approving signs this client in to the local MCP server. It still has to ask separately before touching each app, and again before taking over your mouse and keyboard."
            )
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                detailRow("Client", request.clientName)
                detailRow("Requested access", "Control apps on this Mac through \(AppInfo.displayName)")
                detailRow("Scopes", request.scopes.joined(separator: ", "))
                detailRow("Will return to", redirectDescription)
                detailRow("Resource", request.resource)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(OverlayPalette.attention)
                Text(
                    "Only approve if you just tried to connect this client. You can disconnect it at any time under Connections."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Deny") { submit(approved: false) }
                    .keyboardShortcut(.cancelAction)
                Button("Approve Connection") { submit(approved: true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(OverlayPalette.attention)
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.35), radius: 26, y: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submit(approved: Bool) {
        guard !submitted else { return }
        submitted = true
        if approved { onApprove() } else { onDeny() }
    }
}

// MARK: - Shared pieces

struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                await MainActor.run { copied = false }
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
    }
}

private func header(_ title: String, _ subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
        Text(title)
            .font(.system(size: 28, weight: .bold))
        Text(subtitle)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func emptyCard(icon: String, title: String, message: String) -> some View {
    VStack(spacing: 10) {
        Image(systemName: icon)
            .font(.system(size: 30))
            .foregroundStyle(.secondary)
        Text(title)
            .font(.system(size: 15, weight: .semibold))
        Text(message)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 420)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 36)
    .padding(.horizontal, 24)
    .card()
}

private struct CardStyle: ViewModifier {
    var padding: CGFloat = 18

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

extension View {
    func card(padding: CGFloat = 18) -> some View {
        modifier(CardStyle(padding: padding))
    }
}
