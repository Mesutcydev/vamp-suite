import Discovery
import SharedProtocol
import SwiftUI

/// Main hub window for discovering Macs over `_screenharbor._tcp` (LAN/Tailscale),
/// connecting via the authenticated Vamp stack, and spawning individual spatial app windows.
struct VampVisionHubView: View {
    @EnvironmentObject private var store: VampVisionSessionStore
    @Environment(\.openWindow) private var openWindow

    @State private var showingManualSheet = false
    @State private var manualHostAddress = ""
    @State private var manualPortText = "9471"

    var body: some View {
        NavigationSplitView {
            List {
                Section("Nearby Macs (_screenharbor._tcp)") {
                    if store.discoveredHosts.isEmpty {
                        Label("Searching local network…", systemImage: "bonjour")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.discoveredHosts) { endpoint in
                            hostRow(endpoint)
                        }
                    }
                }

                Section("Tailscale / Manual") {
                    Button {
                        showingManualSheet = true
                    } label: {
                        Label("Connect by Address…", systemImage: "network")
                    }
                }
            }
            .navigationTitle("Vamp Vision")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Text(store.connectionState.statusDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } detail: {
            detailContent
        }
        .onAppear {
            store.startDiscovery()
        }
        .sheet(isPresented: $showingManualSheet) {
            manualConnectionSheet
        }
        .sheet(item: pendingConfirmationBinding) { confirmation in
            VampVisionHostConfirmationView(confirmation: confirmation)
                .environmentObject(store)
        }
    }

    private var pendingConfirmationBinding: Binding<VampVisionPendingHostConfirmation?> {
        Binding(
            get: { store.pendingHostConfirmation },
            set: { newValue in
                if newValue == nil, store.pendingHostConfirmation != nil {
                    store.cancelPendingHostConfirmation()
                }
            }
        )
    }

    @ViewBuilder
    private func hostRow(_ endpoint: ResolvedHostEndpoint) -> some View {
        let isConnected = store.connectedHost?.id == endpoint.id
        Button {
            store.connect(to: endpoint)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(endpoint.metadata.displayName)
                        .font(.headline)
                    Text("\(endpoint.hostname):\(endpoint.port)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let trusted = store.trustedRecord(for: endpoint) {
                        Label(
                            "Trusted · \(trusted.fingerprint.prefix(8))…",
                            systemImage: "checkmark.shield.fill"
                        )
                        .font(.caption2)
                        .foregroundStyle(.green)
                    }
                }
                Spacer()
                if isConnected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                store.forgetTrustedHost(endpoint)
            } label: {
                Label("Forget Trusted Mac", systemImage: "shield.slash")
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let host = store.connectedHost {
            VStack(spacing: 0) {
                if let banner = store.statusBanner {
                    Text(banner)
                        .font(.callout)
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background(.regularMaterial)
                }

                if store.applications.isEmpty {
                    ContentUnavailableView(
                        "Loading Applications",
                        systemImage: "macwindow.on.rectangle",
                        description: Text("Waiting for \(host.metadata.displayName) to publish its app list.")
                    )
                } else {
                    List(store.applications) { app in
                        applicationRow(app, on: host)
                    }
                }
            }
            .navigationTitle(host.metadata.displayName)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if store.trustedRecord(for: host) != nil {
                        Button(role: .destructive) {
                            store.forgetTrustedHost(host)
                        } label: {
                            Label("Forget Trust", systemImage: "shield.slash")
                        }
                    }
                    Button {
                        store.refreshApplicationList()
                    } label: {
                        Label("Refresh Apps", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        store.disconnect()
                    } label: {
                        Label("Disconnect", systemImage: "xmark.circle")
                    }
                }
            }
        } else {
            ContentUnavailableView(
                "Select a Mac",
                systemImage: "desktopcomputer",
                description: Text("Choose a Mac running Vamp Sync to place its application windows in your space.")
            )
        }
    }

    @ViewBuilder
    private func applicationRow(_ app: RemoteApplication, on host: ResolvedHostEndpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.headline)
                    Text(app.isRunning ? "Running" : "Launch on Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Window") {
                    let target = VampVisionWindowTarget(
                        hostID: host.id,
                        hostName: host.metadata.displayName,
                        bundleIdentifier: app.bundleIdentifier,
                        applicationName: app.name
                    )
                    store.focusSpatialTarget(target)
                    openWindow(value: target)
                }
                .buttonStyle(.borderedProminent)
            }

            if !app.windowIDs.isEmpty {
                ForEach(app.windowIDs, id: \.self) { windowID in
                    let title = app.windowTitles?[windowID]
                    Button {
                        let target = VampVisionWindowTarget(
                            hostID: host.id,
                            hostName: host.metadata.displayName,
                            bundleIdentifier: app.bundleIdentifier,
                            applicationName: app.name,
                            windowID: windowID,
                            windowTitle: title
                        )
                        store.focusSpatialTarget(target)
                        openWindow(value: target)
                    } label: {
                        Label(
                            title?.isEmpty == false ? title! : "Window #\(windowID)",
                            systemImage: "macwindow"
                        )
                        .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var manualConnectionSheet: some View {
        NavigationStack {
            Form {
                Section("Mac Address (LAN or Tailscale)") {
                    TextField("macbook.tailnet.ts.net or 192.168.1.20", text: $manualHostAddress)
                        .autocorrectionDisabled()
                    TextField("Signaling Port", text: $manualPortText)
                }
            }
            .navigationTitle("Manual Connection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingManualSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        let port = UInt16(manualPortText) ?? 9471
                        store.connectManual(hostAddress: manualHostAddress, port: port)
                        showingManualSheet = false
                    }
                    .disabled(manualHostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 260)
    }
}
