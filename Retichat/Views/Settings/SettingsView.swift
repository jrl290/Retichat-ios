//
//  SettingsView.swift
//  Retichat
//
//  Full settings screen: service control, identity (→ IdentityView), display names,
//  connection preferences, network interface management.
//  Mirrors Android SettingsScreen.kt.
//

import SwiftUI
import SwiftData

struct SettingsView: View {
    @EnvironmentObject var repository: ChatRepository
    @EnvironmentObject var channelClient: RfedChannelClient
    @StateObject private var vm = SettingsViewModel()
    /// Live RNode lifecycle status feed. Drives the leading status dot for
    /// RNode interface rows so it reflects real connection/configuration
    /// state without waiting for the Apply button. `@StateObject` (not
    /// `@ObservedObject`) so the SwiftUI subscription is established once
    /// and survives parent view re-inits — the singleton itself is never
    /// re-created.
    @StateObject private var rnodeCoord = RNodeInterfaceCoordinator.shared
    @StateObject private var rtnodeBle = RTNodeBluetoothCoordinator.shared
    @StateObject private var localNetwork = LocalNetworkPermission.shared
    /// Devices the AutoInterface has found, read with the interface status.
    @State private var autoInterfacePeers = 0
    @Environment(\.dismiss) private var dismiss
    /// Back from iOS Settings: Bluetooth may have been allowed or denied there.
    @Environment(\.scenePhase) private var scenePhase

    /// Drives the Identity row's subtitle (distro held or not).
    @StateObject private var distroClient = RfedDistroClient.shared
    @State private var showIdentity = false
    /// onAppear also fires when returning from the pushed Identity screen;
    /// reloading interfaces then would discard unapplied interface edits.
    @State private var didLoadInterfaces = false
    @State private var showRevertAlert = false
    @State private var showAddInterface = false
    @State private var showInterfaceTypeChooser = false
    @State private var addingKind: InterfaceKind = .tcpClient
    @State private var newInterfaceName = ""
    @State private var newInterfaceHost = ""
    @State private var newInterfacePort = ""
    /// Working RNode profile while the editor sheet is open.
    @State private var rnodeProfile: RNodeInterfaceProfile = .default
    @State private var editingInterface: PendingInterface?
    @State private var showEditInterface = false
    @State private var notificationStatus: String = "Checking…"

    /// Per-interface online status, keyed by interface name.  Refreshed by
    /// `interfaceStatusTimer` while the Settings screen is visible.  `nil`
    /// means the interface isn't known to the running transport (e.g. service
    /// not started, or pending interfaces that haven't been Applied yet).
    @State private var interfaceOnlineStatus: [String: Bool] = [:]
    @State private var interfaceStatusTimer: Timer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.retichatBackground.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        identityNavRow
                        displayNamesSection
                        privacySection
                        rfedSection
                        notificationSection
                        interfacesSection
                        aboutSection
                    }
                    .padding()
                }
                .blur(radius: (showAddInterface || showEditInterface || showInterfaceTypeChooser) ? 8 : 0)
                .animation(.easeInOut(duration: 0.25), value: showAddInterface || showEditInterface || showInterfaceTypeChooser)
            }
            .navigationDestination(isPresented: $showIdentity) {
                IdentityView()
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if vm.hasChanges {
                            showRevertAlert = true
                        } else {
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Apply") {
                        applySettings()
                    }
                    .disabled(!vm.hasChanges || vm.backupEntryProblem != nil)
                }
            }
            .alert("Unsaved Changes", isPresented: $showRevertAlert) {
                Button("Revert", role: .destructive) {
                    vm.revert()
                    dismiss()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Revert to your original settings and go back?")
            }
            .sheet(isPresented: $showInterfaceTypeChooser) {
                interfaceTypeChooser
            }
            .sheet(isPresented: $showAddInterface) {
                interfaceEditor(existing: nil, kind: addingKind)
            }
            .sheet(isPresented: $showEditInterface) {
                if let iface = editingInterface {
                    interfaceEditor(existing: iface, kind: iface.kind)
                }
            }
            .onAppear {
                if !didLoadInterfaces {
                    didLoadInterfaces = true
                    vm.loadInterfaces(from: repository)
                }
                refreshNotificationStatus()
                rtnodeBle.recheckAuthorization()
                if vm.autoInterfaceEnabled { localNetwork.check() }
                channelClient.startRfedLinkMonitor()
                refreshInterfaceStatus()
                interfaceStatusTimer?.invalidate()
                interfaceStatusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                    refreshInterfaceStatus()
                }
            }
            .onDisappear {
                localNetwork.stop()
                channelClient.stopRfedLinkMonitor()
                interfaceStatusTimer?.invalidate()
                interfaceStatusTimer = nil
            }
            .onChange(of: vm.filterStrangers) { _, _ in
                vm.persistFilterStrangersLive()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { rtnodeBle.recheckAuthorization() }
            }
            .onChange(of: rtnodeBle.status) { _, status in
                // Not allowed: the coordinator saved the switch off; show it off.
                if status == .denied { vm.rtnodeBluetoothDenied() }
            }
            .onChange(of: vm.autoInterfaceEnabled) { _, on in
                // The first time it's turned on is when iOS asks for Local
                // Network access (LocalNetworkPermission.check).
                if on { localNetwork.check() } else if localNetwork.status != .denied { localNetwork.stop() }
            }
            .onChange(of: localNetwork.status) { _, status in
                if status == .denied { vm.autoInterfaceDenied() }
            }
        }
    }

    // MARK: - Apply

    private func applySettings() {
        // Capture old rfed identity hash before prefs are overwritten so we
        // can derive the OLD unregister destination after vm.apply().
        // Compared as the nodes in use: the field shows the default when none
        // is saved, which is not a change.
        let oldRfedIdentityHash = UserPreferences.shared.effectiveRfedNodeIdentityHash
        let oldBackup = UserPreferences.shared.effectiveRfedBackupNodeIdentityHash
        let newRfedIdentityHash = UserPreferences.normalizedHex(vm.rfedNodeIdentityHash)
        let rfedNodeChanged = (newRfedIdentityHash.isEmpty
            ? UserPreferences.defaultRfedNodeIdentityHash : newRfedIdentityHash) != oldRfedIdentityHash

        // Decided before the baseline moves: names never restart the stack.
        let namesChanged = vm.namesChanged
        let announceChanged = UserPreferences.shared.announceDisplayName
            != (LxmfClient.cleanDisplayName(vm.announceDisplayName, announce: true) ?? "")
        let needsRestart = vm.needsRestart
        let backupChanged = vm.backupChanged

        // Persist all settings to UserDefaults.
        vm.apply()
        vm.applyInterfaces(to: repository)
        vm.markClean()

        // The names take effect at once through the router's setters
        // (DISPLAY_NAMES.md §6); the next announce carries the new one.
        if namesChanged {
            repository.applyDisplayNames(announceChanged: announceChanged)
        }

        // A node given up (another RFed node or backup node, backup switched
        // off): its hello, what waits there pulled, then /forget
        // (RFed-spec-next RFed.md §7.3; RfedBackup). Now when the stack runs
        // on; after its restart when the RFed node changed, which the new
        // stack's start does. The new node's hello registers there.
        if rfedNodeChanged {
            // The channels held at the old RFed node move to the new one
            // first, as on Android and the web: the old node's /forget then
            // ends nothing this device still wants there, and it gets no
            // hello again.
            channelClient.moveChannels(offOldNode: oldRfedIdentityHash, why: "the RFed node given up")
        }
        if rfedNodeChanged || backupChanged {
            RfedBackup.shared.settingsApplied(oldHome: oldRfedIdentityHash, oldBackup: oldBackup,
                                              stackRunning: repository.serviceRunning && !needsRestart)
        }

        guard needsRestart, repository.serviceRunning else { return }
        repository.stopService()
        Task { repository.startService() }
    }

    // MARK: - Identity

    /// Opens Settings → Identity (device + distro addresses and keys).
    /// Android IdentityNavRow (IdentityScreen.kt:63-86); retichat.com Settings
    /// "Identity" row (app.js ~4702). The device hash and QR shortcut that used
    /// to sit here now live on the Identity screen and the chat-list QR button.
    private var identityNavRow: some View {
        Button {
            showIdentity = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.text.rectangle")
                    .font(.title3)
                    .foregroundColor(.retichatPrimary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Identity")
                        .font(.headline)
                        .foregroundColor(.retichatOnSurface)
                    Text(distroClient.hasDistro
                         ? "Device + distro addresses and keys"
                         : "Device address and keys · no distro yet")
                        .font(.caption)
                        .foregroundColor(.retichatOnSurfaceVariant)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
            .padding(14)
            .glassBackground(cornerRadius: 12)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Display names (DISPLAY_NAMES.md §6)

    /// Three independent names under the identity, all empty by default.
    /// Saved cleaned on Apply, applied without a restart.
    private var displayNamesSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Display Names")
                    .font(.headline)
                    .foregroundColor(.retichatOnSurface)

                nameField(title: "Announce Display Name", placeholder: "Anonymous",
                          text: $vm.announceDisplayName,
                          hint: "Public. Sent in your announces to the whole network, including other Reticulum apps. Leave empty to stay anonymous.")

                nameField(title: "Message Display Name", placeholder: "No name",
                          text: $vm.messageDisplayName,
                          hint: "Sent inside your messages, only to the people you message.")

                nameField(title: "Channel Display Name", placeholder: "No name",
                          text: $vm.channelDisplayName,
                          hint: "Shown on your channel posts. Anyone who can read a channel can see it. Leave empty to post without a name.")
            }
        }
    }

    private func nameField(title: String, placeholder: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.retichatOnSurfaceVariant)
            TextField(placeholder, text: text)
                .foregroundColor(.retichatOnSurface)
                .padding(10)
                .glassBackground(cornerRadius: 8)
            Text(hint)
                .font(.caption2)
                .foregroundColor(.retichatOnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Privacy

    private var privacySection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Privacy")
                    .font(.headline)
                    .foregroundColor(.retichatOnSurface)

                Toggle(isOn: $vm.filterStrangers) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Privacy filter")
                            .foregroundColor(.retichatOnSurface)
                        Text("Only accept messages from contacts you have explicitly added")
                            .font(.caption)
                            .foregroundColor(.retichatOnSurfaceVariant)
                    }
                }
                .tint(.retichatPrimary)
            }
        }
    }

    // MARK: - RFed Node

    private var rfedSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("RFed Node")
                        .font(.headline)
                        .foregroundColor(.retichatOnSurface)
                    Spacer()
                    rfedNodeStatusIndicator
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Node Identity Hash")
                        .font(.caption)
                        .foregroundColor(.retichatOnSurfaceVariant)
                    TextField("32-char hex", text: $vm.rfedNodeIdentityHash)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.retichatOnSurface)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(10)
                        .glassBackground(cornerRadius: 8)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("LXMF Propagation")
                        .font(.caption)
                        .foregroundColor(.retichatOnSurfaceVariant)
                    TextField(
                        vm.derivedLxmfPropHex.isEmpty ? "32-char hex (optional)" : vm.derivedLxmfPropHex,
                        text: $vm.rfedLxmfPropOverride
                    )
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.retichatOnSurface)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(10)
                    .glassBackground(cornerRadius: 8)
                }

                Text("Enter the RFed Node's public identity hash. Notify, channel, delivery, distro and LXMF propagation hashes are derived automatically. Leave the propagation field empty to use the derived address, or enter a different one to override it. Changes take effect on next service restart.")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)

                backupNodeSettings
            }
        }
    }

    /// The backup node (RFed-spec-next RFed.md §7.3): a second RFed node that
    /// keeps the same registrations and serves this device while its RFed
    /// node cannot be reached. On by default; with "Automatic Backup Node" on
    /// (the default) the RFed node names it, otherwise the user enters one.
    @ViewBuilder
    private var backupNodeSettings: some View {
        Toggle(isOn: $vm.rfedBackupOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Backup Node")
                    .foregroundColor(.retichatOnSurface)
                Text("A second RFed node keeps your channels, Distro and notifications, and serves you while your RFed node cannot be reached")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
        }
        .tint(.retichatPrimary)

        if vm.rfedBackupOn {
            Toggle(isOn: $vm.rfedBackupAutomatic) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Automatic Backup Node")
                        .foregroundColor(.retichatOnSurface)
                    Text("Your RFed node names one for you")
                        .font(.caption)
                        .foregroundColor(.retichatOnSurfaceVariant)
                }
            }
            .tint(.retichatPrimary)
        }

        if vm.rfedBackupOn && vm.rfedBackupAutomatic {
            VStack(alignment: .leading, spacing: 4) {
                Text("Backup RFed Node")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                Text(vm.backupNamedLine)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
        }

        if vm.rfedBackupOn && !vm.rfedBackupAutomatic {
            VStack(alignment: .leading, spacing: 4) {
                Text("Backup RFed Node")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                TextField("Node identity hash", text: $vm.rfedBackupNodeIdentityHash)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.retichatOnSurface)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(10)
                    .glassBackground(cornerRadius: 8)
                if let problem = vm.backupEntryProblem {
                    Text(problem)
                        .font(.caption2)
                        .foregroundColor(.red)
                }
                Text("Leave it empty for no backup node.")
                    .font(.caption2)
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
        }

        if let inUse = vm.nodeInUseLine {
            Text(inUse)
                .font(.caption)
                .foregroundColor(.orange)
        }
    }

    private var rfedNodeStatusIndicator: some View {
        let (color, label): (Color, String) = {
            switch channelClient.rfedNodeStatus {
            case .connected:    return (.green, "Reachable")
            case .establishing: return (.orange, "Linking…")
            case .unreachable:  return (.red, "No path")
            case .unknown:      return (.gray, "")
            }
        }()
        return HStack(spacing: 5) {
            if channelClient.rfedNodeStatus != .unknown {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                Text(label)
                    .font(.caption)
                    .foregroundColor(color)
            }
        }
    }

    // MARK: - Notifications

    private var notificationSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Notifications")
                    .font(.headline)
                    .foregroundColor(.retichatOnSurface)

                HStack {
                    Image(systemName: notificationStatus == "Enabled"
                          ? "bell.badge.fill" : "bell.slash")
                        .foregroundColor(notificationStatus == "Enabled"
                                         ? .retichatPrimary : .retichatOnSurfaceVariant)

                    Text(notificationStatus)
                        .foregroundColor(.retichatOnSurface)

                    Spacer()

                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("iOS Settings")
                            Image(systemName: "arrow.up.right.square")
                        }
                        .font(.caption)
                    }
                    .tint(.retichatPrimary)
                }

                Text("Message notifications are delivered when the app runs in the background or you're in a different chat.")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
        }
    }

    private func refreshNotificationStatus() {
        NotificationManager.shared.checkPermission { status in
            switch status {
            case .authorized:
                notificationStatus = "Enabled"
            case .denied:
                notificationStatus = "Denied"
            case .provisional:
                notificationStatus = "Provisional"
            case .notDetermined:
                notificationStatus = "Not requested"
            case .ephemeral:
                notificationStatus = "Ephemeral"
            @unknown default:
                notificationStatus = "Unknown"
            }
        }
    }

    // MARK: - Interfaces

    private var interfacesSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Network Interfaces")
                        .font(.headline)
                        .foregroundColor(.retichatOnSurface)
                    Spacer()
                    Button {
                        showInterfaceTypeChooser = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                    .tint(.retichatPrimary)
                }

                if vm.pendingInterfaces.isEmpty {
                    defaultTcpCard
                    // Second (James, 2026-10-19).
                    if LocalNetworkPermission.multicastAvailable {
                        localNetworkCard
                    }
                    rtnodeBluetoothCard
                } else {
                    // Show the default-endpoints row alongside user interfaces
                    // so it's always visible with the same visual weight.
                    defaultTcpCard
                    // Second (James, 2026-10-19).
                    if LocalNetworkPermission.multicastAvailable {
                        localNetworkCard
                    }
                    rtnodeBluetoothCard

                    // NOTE: We deliberately use ForEach on the *value* collection (not
                    // ForEach($vm.pendingInterfaces)) and synthesize the Toggle binding
                    // by ID lookup. Index-derived bindings produced by ForEach($…) crash
                    // ("Fatal error: Index out of range" inside SwiftUI.ToggleState.stateFor)
                    // when a row is removed mid-update — the SwiftUI internal aggregate
                    // Toggle still holds a Binding<Bool> capturing the now-invalid index.
                    ForEach(vm.pendingInterfaces) { iface in
                        let ifaceID = iface.id
                        HStack {
                            Circle()
                                .fill(interfaceDotColor(for: iface))
                                .frame(width: 8, height: 8)

                            Image(systemName: iface.kind.symbolName)
                                .font(.body)
                                .foregroundColor(.retichatOnSurfaceVariant)
                                .frame(width: 18)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(iface.name)
                                    .font(.subheadline)
                                    .foregroundColor(.retichatOnSurface)
                                Text(interfaceSubtitle(for: iface))
                                    .font(.caption)
                                    .foregroundColor(.retichatOnSurfaceVariant)
                                if iface.type == InterfaceKind.rnode.rawValue,
                                   rnodeCoord.status(forID: iface.id) == .notAnswering {
                                    Text("Not answering: restart the RNode")
                                        .font(.caption)
                                        .foregroundColor(.retichatError)
                                }
                            }

                            Spacer()

                            Toggle("", isOn: Binding<Bool>(
                                get: {
                                    vm.pendingInterfaces.first(where: { $0.id == ifaceID })?.enabled ?? false
                                },
                                set: { newValue in
                                    if let idx = vm.pendingInterfaces.firstIndex(where: { $0.id == ifaceID }) {
                                        vm.pendingInterfaces[idx].enabled = newValue
                                    }
                                }
                            ))
                            .tint(.retichatPrimary)
                            .labelsHidden()

                            Button {
                                openEditor(for: iface)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.body)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .tint(.retichatOnSurfaceVariant)

                            Button {
                                // Defer to the next runloop tick so the current SwiftUI
                                // update cycle finishes before the array shrinks.
                                DispatchQueue.main.async {
                                    vm.pendingInterfaces.removeAll { $0.id == ifaceID }
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.body)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .tint(.retichatError)
                        }
                        .padding(.vertical, 4)
                    }

                    if vm.pendingInterfaces.contains(where: { $0.kind == .rnode }) {
                        rnodeBackgroundCard
                    }
                }
            }
        }
    }

    /// "RNodes in the background" (James, 2026-12-18), shown once an RNode is
    /// set up. Off by default: an RNode hands the phone every packet it hears
    /// and a channel report every few seconds, and each wakes a suspended
    /// Retichat. Saved by Apply with no restart, since it is read when a
    /// background run ends (BluetoothRestoration.releasesRNodes).
    private var rnodeBackgroundCard: some View {
        HStack(alignment: .top) {
            // Lines up with the status dot of the rows above.
            Color.clear
                .frame(width: 8, height: 8)

            Image(systemName: "battery.25")
                .font(.body)
                .foregroundColor(.retichatOnSurfaceVariant)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 4) {
                Text("RNodes in the background")
                    .font(.subheadline)
                    .foregroundColor(.retichatOnSurface)
                Text("Off: Retichat uses your RNodes only while it is open. While it is in the background, nothing reaches it over them: a message sent to you then arrives when you open Retichat if the sender's app left it at a propagation node. Messages over the internet still arrive as notifications.")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                Text("On: Retichat stays connected to your RNodes in the background. An RNode hands your phone every packet it hears and a status report every few seconds, and each one wakes Retichat, so this uses a lot of battery. An RTNode does neither.")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            Toggle("", isOn: $vm.rnodeBackgroundEnabled)
                .tint(.retichatPrimary)
                .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    /// Toggle card for the invisible default TCP backbones, mirroring
    /// Android's `DefaultTcpCard`.  No delete button — the user can only
    /// enable or disable the feature; the endpoint list is managed internally.
    /// Shows a connection dot matching the other interface rows.
    private var defaultTcpCard: some View {
        HStack {
            Circle()
                .fill(defaultTcpDotColor)
                .frame(width: 8, height: 8)

            Image(systemName: "network")
                .font(.body)
                .foregroundColor(.retichatOnSurfaceVariant)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Default Public Endpoints")
                    .font(.subheadline)
                    .foregroundColor(.retichatOnSurface)
                Text("TCP Client")
                    .font(.caption)
                    .foregroundColor(.retichatPrimary)
                // The three the running stack uses, picked at its start;
                // none when the user's own interfaces are in use.
                if !repository.defaultBackbonesInUse.isEmpty {
                    Text(repository.defaultBackbonesInUse.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.retichatOnSurfaceVariant)
                }
            }

            Spacer()

            Toggle("", isOn: $vm.defaultTcpEnabled)
                .tint(.retichatPrimary)
                .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    /// Toggle card for the Bluetooth link to any RTNode in range. Like the
    /// default endpoints there is nothing to set up, only on or off
    /// (RTNodeBluetoothCoordinator); the line under it is the live status.
    /// Off by default: turning it on and pressing Apply restarts a running
    /// stack (needsRestart), whose start starts the coordinator, and only
    /// then does iOS ask for Bluetooth permission. iOS asks once: after
    /// Don't Allow the switch is saved off and held off, and the card links
    /// to iOS Settings, like the Notifications card; allowed there, the
    /// switch works again.
    private var rtnodeBluetoothCard: some View {
        HStack {
            Circle()
                .fill(rtnodeDotColor)
                .frame(width: 8, height: 8)

            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.body)
                .foregroundColor(.retichatOnSurfaceVariant)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Nearby RTNode")
                    .font(.subheadline)
                    .foregroundColor(.retichatOnSurface)
                Text("Bluetooth")
                    .font(.caption)
                    .foregroundColor(.retichatPrimary)
                Text(rtnodeStatusText)
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                if rtnodeBle.status == .denied {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Open Settings")
                            Image(systemName: "arrow.up.right.square")
                        }
                        .font(.caption)
                    }
                    .tint(.retichatPrimary)
                }
            }

            Spacer()

            Toggle("", isOn: $vm.rtnodeBluetoothEnabled)
                .tint(.retichatPrimary)
                .labelsHidden()
                // Turned on, it would only be saved off again: iOS will not ask.
                .disabled(rtnodeBle.status == .denied)
        }
        .padding(.vertical, 4)
    }

    /// On/off for the built-in AutoInterface (James, 2026-10-19): finds
    /// other Reticulum devices on the same Wi-Fi or Ethernet network and talks
    /// to them directly. Can't be removed, off by default; shown only where it
    /// can work (LocalNetworkPermission.multicastAvailable). Turning it on
    /// makes iOS ask for Local Network access if it hasn't, and Apply restarts
    /// the stack with the interface (needsRestart). Refused, the switch goes
    /// off and the card links to iOS Settings. The last line is the live
    /// status: how many devices it has found.
    private var localNetworkCard: some View {
        HStack {
            Circle()
                .fill(localNetworkDotColor)
                .frame(width: 8, height: 8)

            Image(systemName: "wifi")
                .font(.body)
                .foregroundColor(.retichatOnSurfaceVariant)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Local network")
                    .font(.subheadline)
                    .foregroundColor(.retichatOnSurface)
                Text("AutoInterface")
                    .font(.caption)
                    .foregroundColor(.retichatPrimary)
                Text(localNetworkStatusText)
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
                if localNetwork.status == .denied {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Open Settings")
                            Image(systemName: "arrow.up.right.square")
                        }
                        .font(.caption)
                    }
                    .tint(.retichatPrimary)
                }
            }

            Spacer()

            Toggle("", isOn: $vm.autoInterfaceEnabled)
                .tint(.retichatPrimary)
                .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    /// Whether the running stack has the AutoInterface: it was saved on when
    /// the stack started, or the last Apply restarted it so.
    private var localNetworkRunning: Bool {
        repository.serviceRunning && UserPreferences.shared.autoInterfaceEnabled && !vm.needsRestart
    }

    private var localNetworkStatusText: String {
        if localNetwork.status == .denied { return "Allow Local Network for Retichat in iOS Settings" }
        guard vm.autoInterfaceEnabled else { return "Off" }
        guard localNetworkRunning else { return "On after Apply" }
        switch autoInterfacePeers {
        case 0: return "Looking for Reticulum devices on this network"
        case 1: return "1 device found on this network"
        default: return "\(autoInterfacePeers) devices found on this network"
        }
    }

    /// Grey off, yellow looking, green with a device found, red refused.
    private var localNetworkDotColor: Color {
        if localNetwork.status == .denied { return .retichatError }
        guard vm.autoInterfaceEnabled, localNetworkRunning else { return .retichatOnSurfaceVariant }
        return autoInterfacePeers > 0 ? .retichatSuccess : .orange
    }

    private var rtnodeStatusText: String {
        switch (rtnodeBle.status, vm.rtnodeBluetoothEnabled) {
        // Whatever the switch: it is off, and this is how to turn it on.
        case (.denied, _): return "Allow Bluetooth for Retichat in iOS Settings"
        case (_, false): return "Off"
        case (.off, _): return "Not running"
        case (.searching, _): return "Looking for an RTNode in range"
        case (.connecting, _): return "Connecting…"
        case (.connected(let id), _): return "Connected to RTNode \(id)"
        case (.unavailable(let why), _): return why
        }
    }

    /// Grey off, yellow looking or connecting, green linked, red when
    /// Bluetooth itself is unavailable.
    private var rtnodeDotColor: Color {
        guard vm.rtnodeBluetoothEnabled else { return .retichatOnSurfaceVariant }
        switch rtnodeBle.status {
        case .off: return .retichatOnSurfaceVariant
        case .searching, .connecting: return .orange
        case .connected: return .retichatSuccess
        case .unavailable, .denied: return .retichatError
        }
    }

    /// Dot color for the default-endpoint card.  Green when the service is
    /// running and defaults are enabled (the backbones are live); gray
    /// otherwise (disabled or service not running).
    private var defaultTcpDotColor: Color {
        guard vm.defaultTcpEnabled else { return .retichatOnSurfaceVariant }
        guard repository.serviceRunning else { return .retichatOnSurfaceVariant }
        return .retichatSuccess
    }

    /// Subtitle text for an interface row, based on type.
    private func interfaceSubtitle(for iface: PendingInterface) -> String {
        switch iface.kind {
        case .tcpClient:
            return "TCP • \(iface.targetHost):\(String(iface.targetPort))"
        case .rnode:
            if let p = RNodeInterfaceProfile(jsonString: iface.configJSON) {
                let dev = p.peripheralName.isEmpty ? "No device paired" : p.peripheralName
                let mhz = RNodeRadioConfig.megahertzText(forHz: p.radio.frequency) + " MHz"
                // Profiles saved before the editor checked the range can
                // hold one the interface rejects; say so on the row.
                guard RNodeRadioConfig.frequencyRange.contains(p.radio.frequency) else {
                    return "RNode • \(dev) • \(mhz) • frequency out of range"
                }
                return "RNode • \(dev) • \(mhz)"
            }
            return "RNode • not configured"
        }
    }

    /// Open the editor sheet for an existing row, prefilling state.
    private func openEditor(for iface: PendingInterface) {
        editingInterface = iface
        newInterfaceName = iface.name
        newInterfaceHost = iface.targetHost
        newInterfacePort = String(iface.targetPort)
        rnodeProfile = RNodeInterfaceProfile(jsonString: iface.configJSON) ?? .default
        showEditInterface = true
    }

    private func interfaceDotColor(for iface: PendingInterface) -> Color {
        if !iface.enabled {
            return .retichatOnSurfaceVariant
        }
        // Row hasn't been applied (new, or edited since last Apply): the
        // transport doesn't know about this configuration yet, so don't
        // claim it's offline — show a neutral "pending Apply" indicator.
        if vm.isUnsaved(iface) {
            return .retichatOnSurfaceVariant
        }
        // RNode rows: consult the coordinator's live lifecycle status so the
        // dot follows the project-wide convention
        // (grey idle / yellow trying / green ready / red failed) without
        // requiring the user to press Apply. As a robustness fallback, if the
        // coordinator hasn't reported anything yet but the Reticulum transport
        // already knows the interface is online, treat that as ready — the
        // transport's view is authoritative for actual data flow.
        if iface.type == InterfaceKind.rnode.rawValue {
            let transportOnline = repository.serviceRunning ? interfaceOnlineStatus[iface.name] : nil
            switch rnodeCoord.status(forID: iface.id) {
            case .ready:
                return .retichatSuccess
            case .connecting, .configuring:
                return .orange
            case .failed:
                // Coordinator thinks we failed, but transport may have
                // succeeded out-of-band (e.g. after a restart) — prefer the
                // authoritative transport view if it says online.
                return transportOnline == true ? .retichatSuccess : .retichatError
            case .notAnswering:
                return .retichatError
            case .idle:
                if transportOnline == true { return .retichatSuccess }
                if transportOnline == false { return .retichatError }
                return .retichatOnSurfaceVariant
            }
        }
        // The transport reports per-interface TCP connectivity.  An interface
        // is only green when it's been registered with transport AND its
        // socket is currently connected — a fake/unreachable host stays red.
        guard repository.serviceRunning else {
            return .retichatError
        }
        switch interfaceOnlineStatus[iface.name] {
        case .some(true):  return .retichatSuccess
        case .some(false): return .retichatError
        case .none:
            // Unknown to transport (config not yet applied / service starting):
            // show red so an unconnected interface never appears green.
            return .retichatError
        }
    }

    /// Poll the running Reticulum transport for the current online status of
    /// each pending interface and update `interfaceOnlineStatus`.
    private func refreshInterfaceStatus() {
        let names = vm.pendingInterfaces.map(\.name)
        guard repository.serviceRunning else {
            if !interfaceOnlineStatus.isEmpty { interfaceOnlineStatus = [:] }
            if autoInterfacePeers != 0 { autoInterfacePeers = 0 }
            return
        }
        let bridge = RetichatBridge.shared
        let peers = bridge.autoInterfacePeerCount()
        if peers != autoInterfacePeers { autoInterfacePeers = peers }
        var next: [String: Bool] = [:]
        for name in names {
            if let online = bridge.interfaceOnline(name: name) {
                next[name] = online
            }
        }
        if next != interfaceOnlineStatus {
            interfaceOnlineStatus = next
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("About")
                    .font(.headline)
                    .foregroundColor(.retichatOnSurface)

                HStack {
                    Text("Version")
                        .foregroundColor(.retichatOnSurfaceVariant)
                    Spacer()
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                        .foregroundColor(.retichatOnSurface)
                }

                HStack {
                    Text("Build")
                        .foregroundColor(.retichatOnSurfaceVariant)
                    Spacer()
                    Text(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")
                        .foregroundColor(.retichatOnSurface)
                }

                Text("Built on Reticulum & LXMF")
                    .font(.caption)
                    .foregroundColor(.retichatOnSurfaceVariant)
            }
        }
    }

    // MARK: - Interface type chooser sheet

    private var interfaceTypeChooser: some View {
        NavigationStack {
            ZStack {
                Color.retichatBackground.ignoresSafeArea()
                VStack(spacing: 12) {
                    ForEach(InterfaceKind.allCases) { kind in
                        Button {
                            beginAdd(kind: kind)
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: kind.symbolName)
                                    .font(.title2)
                                    .foregroundColor(.retichatPrimary)
                                    .frame(width: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(kind.displayName)
                                        .font(.headline)
                                        .foregroundColor(.retichatOnSurface)
                                    Text(kind.helpText)
                                        .font(.caption)
                                        .foregroundColor(.retichatOnSurfaceVariant)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.retichatOnSurfaceVariant)
                            }
                            .padding(14)
                            .glassBackground(cornerRadius: 12)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding()
            }
            .navigationTitle("Add Interface")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { showInterfaceTypeChooser = false }
                }
            }
        }
    }

    /// Pick a kind from the chooser, prefill state, and open the matching editor.
    private func beginAdd(kind: InterfaceKind) {
        addingKind = kind
        editingInterface = nil
        switch kind {
        case .tcpClient:
            newInterfaceName = ""
            newInterfaceHost = ""
            newInterfacePort = "4242"
        case .rnode:
            newInterfaceName = "RNode"
            rnodeProfile = .default
        }
        showInterfaceTypeChooser = false
        // Defer so the chooser sheet finishes dismissing before the next presents.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            showAddInterface = true
        }
    }

    // MARK: - Interface Editor Sheet (type-routed)

    @ViewBuilder
    private func interfaceEditor(existing: PendingInterface?, kind: InterfaceKind) -> some View {
        switch kind {
        case .tcpClient:
            tcpInterfaceEditor(existing: existing)
        case .rnode:
            rnodeInterfaceEditor(existing: existing)
        }
    }

    // MARK: - TCP editor

    private func tcpInterfaceEditor(existing: PendingInterface?) -> some View {
        NavigationStack {
            ZStack {
                Color.retichatBackground.ignoresSafeArea()
                VStack(spacing: 16) {
                    TextField("Name", text: $newInterfaceName)
                        .foregroundColor(.retichatOnSurface)
                        .padding(10)
                        .glassBackground(cornerRadius: 8)

                    TextField("Host / IP", text: $newInterfaceHost)
                        .foregroundColor(.retichatOnSurface)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .padding(10)
                        .glassBackground(cornerRadius: 8)

                    TextField("Port", text: $newInterfacePort)
                        .foregroundColor(.retichatOnSurface)
                        .keyboardType(.numberPad)
                        .padding(10)
                        .glassBackground(cornerRadius: 8)

                    Spacer()
                }
                .padding()
            }
            .navigationTitle(existing == nil ? "Add TCP Interface" : "Edit TCP Interface")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismissEditors() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { saveTCPInterface(existing: existing) }
                        .disabled(newInterfaceHost.isEmpty || newInterfaceName.isEmpty)
                }
            }
        }
    }

    private func saveTCPInterface(existing: PendingInterface?) {
        let port = Int(newInterfacePort) ?? 4242
        if let existing = existing,
           let idx = vm.pendingInterfaces.firstIndex(where: { $0.id == existing.id }) {
            vm.pendingInterfaces[idx].type = InterfaceKind.tcpClient.rawValue
            vm.pendingInterfaces[idx].name = newInterfaceName
            vm.pendingInterfaces[idx].targetHost = newInterfaceHost
            vm.pendingInterfaces[idx].targetPort = port
            vm.pendingInterfaces[idx].configJSON = nil
        } else {
            vm.pendingInterfaces.append(PendingInterface(
                id: UUID().uuidString,
                type: InterfaceKind.tcpClient.rawValue,
                name: newInterfaceName,
                targetHost: newInterfaceHost,
                targetPort: port,
                enabled: true,
                configJSON: nil
            ))
        }
        dismissEditors()
    }

    // MARK: - RNode editor

    private func rnodeInterfaceEditor(existing: PendingInterface?) -> some View {
        NavigationStack {
            RNodeInterfaceEditorView(
                name: $newInterfaceName,
                profile: $rnodeProfile,
                isEditing: existing != nil,
                onSave: { saveRNodeInterface(existing: existing) },
                onCancel: { dismissEditors() }
            )
        }
    }

    private func saveRNodeInterface(existing: PendingInterface?) {
        let json = rnodeProfile.jsonString
        if let existing = existing,
           let idx = vm.pendingInterfaces.firstIndex(where: { $0.id == existing.id }) {
            vm.pendingInterfaces[idx].type = InterfaceKind.rnode.rawValue
            vm.pendingInterfaces[idx].name = newInterfaceName
            vm.pendingInterfaces[idx].targetHost = ""
            vm.pendingInterfaces[idx].targetPort = 0
            vm.pendingInterfaces[idx].configJSON = json
        } else {
            vm.pendingInterfaces.append(PendingInterface(
                id: UUID().uuidString,
                type: InterfaceKind.rnode.rawValue,
                name: newInterfaceName,
                targetHost: "",
                targetPort: 0,
                enabled: true,
                configJSON: json
            ))
        }
        dismissEditors()
    }

    private func dismissEditors() {
        showAddInterface = false
        showEditInterface = false
        editingInterface = nil
    }
}
