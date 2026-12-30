//
//  RetichatApp.swift
//  Retichat
//
//  App entry point.
//  Sets up SwiftData ModelContainer, injects ChatRepository, handles
//  scene lifecycle, push notifications, and deep‑link URLs.
//

import SwiftUI
import SwiftData
import UserNotifications
import os

// MARK: - AppDelegate (early notification setup)

class RetichatAppDelegate: NSObject, UIApplicationDelegate {
    /// OS-level background task token for immediate background execution.
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid

    /// Notice level: a launch iOS makes in the background has no console.
    private let launchLog = Logger(subsystem: "com.retichat", category: "Launch")

    /// Shared repository — created in didFinishLaunching so it’s available
    /// by the time `didReceiveRemoteNotification` fires on cold launch.
    let repository = ChatRepository()

    /// Shared ModelContainer — same instance used by the SwiftUI App struct.
    let modelContainer: ModelContainer = {
        do {
            return try ModelContainer(for:
                ContactEntity.self,
                ChatEntity.self,
                MessageEntity.self,
                AttachmentEntity.self,
                GroupMemberEntity.self,
                InterfaceConfigEntity.self,
                ChannelEntity.self,
                ChannelMessageEntity.self,
                ChannelSenderEntity.self,
                ChannelNameStateEntity.self,
                ChannelMembershipEntity.self,
                DistroOutboxEntity.self,
                GroupStatusCopyEntity.self,
                GroupHeldEntity.self,
                GroupHeldArrivalEntity.self
            )
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }()

    /// Channel client — shared across the app.
    let channelClient = RfedChannelClient()

    /// What RFed holds, collected in order: wakes over the mesh, links this
    /// device doesn't hold, and the 6-hour check over a slow route.
    private lazy var collector = RfedCollect(repository: repository, channelClient: channelClient)

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // The app is dark-only (ContentView .preferredColorScheme(.dark)), but
        // that reaches only the view tree, not the keyboard, which draws in a
        // window of its own: on the iPad the RNode frequency fields' number pad
        // came up white with light digits (James, 2026-11-13). Info.plist's
        // UIUserInterfaceStyle Dark makes every window of the app dark, and
        // this line asks every text field (SwiftUI's TextField is a
        // UITextField) for the dark keyboard as well.
        UITextField.appearance().keyboardAppearance = .dark
        // Must set delegate before any notification arrives
        NotificationManager.shared.configure()
        // Clean up stale NSE handoff files from previous session
        PendingNotification.cleanup()
        // Wire up model context early so push handler can use the repository
        repository.configure(modelContext: modelContainer.mainContext)
        // What this device owes its distro (RFed SPEC §17.12, §17.11) is kept in the same store.
        DistroOutboxRuntime.shared.configure(container: modelContainer)
        // A channel membership message from another device of the distro lands here (§17.12 rule 6).
        RfedDistroClient.shared.onChannelSync = { [weak channelClient = self.channelClient] marker, fromDistro, signedByDistro in
            channelClient?.handleDistroChannelSync(marker: marker, fromDistro: fromDistro, signedByDistro: signedByDistro) ?? false
        }
        // iOS relaunches the app in the background for a saved RNode or a
        // nearby RTNode it kept linked after ending the app, and drops the
        // radio unless the app makes that central again within 15 s. Nothing
        // here says this is that launch (BluetoothRestoration), so with a
        // Bluetooth radio to restore the stack, which makes both centrals,
        // starts now rather than when the app comes up; when a central's
        // state comes back, the background task keeps the app running while
        // the link returns and messages are handled.
        NotificationCenter.default.addObserver(forName: BluetoothRestoration.restored, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.launchLog.notice("Bluetooth state restored: keeping the app running")
                self.beginBackgroundExecution(repository: self.repository)
            }
        }
        // The 6-hour check collects what RFed holds, in order (RfedCollect);
        // a link opened for requests says the hello, which does the same.
        repository.collectAll = { [weak self] why in self?.collector.request(why: why) }
        // A wake RFed sent to this device's own relay over the mesh
        // (MeshWake.swift): it collects what RFed holds, in order, so a
        // suspended app reached only by Bluetooth collects its messages too.
        NotificationCenter.default.addObserver(forName: MeshWake.received, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let opened = note.userInfo?[MeshWake.payloadKey] as? String,
                      var wake = MeshWake.parse(opened) else {
                    self.launchLog.notice("Mesh wake: not one this alias opens, ignored")
                    return
                }
                // A backup node chosen after the wake address was hosted is
                // this device's too (RfedBackup, RFed-spec-next RFed.md §7.3).
                if RfedBackup.shared.isBackup(link: wake.node) { wake.namesHome = true }
                guard wake.namesHome else {
                    // RFed-spec-next RFed.md §6.3: a device acts only on a wake
                    // that names its home or backup node.
                    self.launchLog.notice("Mesh wake naming another node, ignored")
                    return
                }
                // The message's notification is posted under this id when
                // it arrives (NotificationIds), whichever wake brought it.
                let message = wake.message.map { String(NotificationIds.requestIdentifier(messageId: $0).prefix(16)) } ?? "-"
                if let channel = wake.channel {
                    // A channel with its push toggle on (RfedNotifyRegistrar):
                    // its posts wait at RFed until pulled.
                    let channelHex = String(channel.hexString.prefix(8))
                    guard self.channelClient.hasChannel(channelHashHex: channel.hexString) else {
                        self.launchLog.notice("Mesh wake from RFed for channel \(channelHex, privacy: .public), not a channel here: ignored")
                        return
                    }
                    self.launchLog.notice("Mesh wake from RFed for channel \(channelHex, privacy: .public), message \(message, privacy: .public): collecting")
                    self.collector.request(why: "a wake for channel \(channelHex)", naming: wake.node)
                } else {
                    self.launchLog.notice("Mesh wake from RFed for message \(message, privacy: .public): collecting")
                    self.collector.request(why: "a wake for message \(message)", naming: wake.node)
                }
            }
        }
        // A saved RNode counts only with "RNodes in the background" on: off,
        // its link was let go before the app was suspended, so iOS has none
        // to relaunch it for (BluetoothRestoration.releasesRNodes).
        if BluetoothRestoration.startsStackAtLaunch(savedRNode: repository.hasEnabledRNode && UserPreferences.shared.rnodeBackgroundEnabled,
                                                    rtnodeSwitchOn: UserPreferences.shared.rtnodeBluetoothEnabled) {
            launchLog.notice("Bluetooth radio configured: starting the stack at launch")
            repository.startService()
        }
        return true
    }

    // MARK: - APNs — token delivery

    /// Called (potentially every launch) after `registerForRemoteNotifications()`.
    /// Stores the token so it can be sent to the rfed notify relay once that bridge is built.
    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        let oldToken = UserPreferences.shared.apnsDeviceToken
        UserPreferences.shared.apnsDeviceToken = hex

        // Log enough of the token to compare against the bridge's stored row
        // without writing the full secret to disk.
        let suffix = hex.count >= 8 ? String(hex.suffix(8)) : hex
        let changed = (hex != oldToken)
        print("[APNs] device token registered tail=…\(suffix) len=\(hex.count) changed=\(changed)")

        // If the token changed (or is new), re-register with the rfed APNs bridge.
        if hex != oldToken, !repository.ownHash.isEmpty,
              !UserPreferences.shared.effectiveRfedNodeIdentityHash.isEmpty {
            ApnsTokenRegistrar.shared.registerIfNeeded(subscriberHash: repository.ownHash)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("[APNs] registration failed: \(error)")
    }

    // MARK: - APNs — silent background push

    /// Fired when a push arrives while the app is running.
    /// The NSE handles `mutable-content` alerts, but the app must still react
    /// to rfed wake pushes that arrive as `content-available` notifications or
    /// that bypass the NSE entirely.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard userInfo["rfed"] != nil else {
            completionHandler(.noData)
            return
        }

        let isActive = application.applicationState == .active
        let hasContentAvailable = apsFlag(userInfo, key: "content-available")
        let hasMutableContent = apsFlag(userInfo, key: "mutable-content")
        print(
            "[APNs] remote push received active=\(isActive) " +
            "content-available=\(hasContentAvailable) " +
            "mutable-content=\(hasMutableContent)"
        )

        Task { @MainActor [weak self] in
            guard let self else {
                completionHandler(.failed)
                return
            }

            // --- Explicit APNs push receipt log ---
            print("[APNs] didReceiveRemoteNotification: APNs push received, importing NSE messages")

            // Import any message the NSE already fetched before we decide
            // whether we also need to wake the full stack.
            self.repository.importNSEMessages()
            self.channelClient.importNSEBlobs()

            // A wake naming the backup node links there, and at each wake the
            // app links home, a link that cannot be made turning to the backup
            // (RfedBackup, RFed-spec-next RFed.md §7.3). The wake opens with
            // the alias while the stack runs; a start does the same by itself.
            if self.repository.serviceRunning {
                RfedBackup.shared.woken(link: RfedBackup.shared.wakeNode(userInfo))
            }
            self.collectAfterWake(isActive: isActive)

            completionHandler(.newData)
        }
    }

    /// A wake from RFed through APNs: collect what it holds for this device.
    /// A wake over the mesh collects through RfedCollect.
    private func collectAfterWake(isActive: Bool) {
        if isActive {
            if repository.serviceRunning {
                repository.pollPropagationNode(force: true)
                // RFed's deferred distro queue drains through /distro/pull.
                // pull() coalesces and is a no-op without a distro. A cold
                // start pulls after registering instead.
                Task { await RfedDistroClient.shared.pull() }
            } else {
                repository.startService()
            }
        } else {
            if !repository.serviceRunning {
                repository.startService()
            } else {
                // See above: the distro's deferred queue drains only by pull.
                Task { await RfedDistroClient.shared.pull() }
            }
            beginBackgroundExecution(repository: repository, forcePoll: true)
        }
    }

    private func apsFlag(_ userInfo: [AnyHashable: Any], key: String) -> Bool {
        guard let aps = userInfo["aps"] as? [AnyHashable: Any] else { return false }
        if let value = aps[key] as? NSNumber {
            return value.intValue != 0
        }
        return false
    }

    // MARK: - Immediate background execution

    /// Request background time from the OS (~30 seconds guaranteed).
    /// This keeps the Rust stack alive long enough to flush outbound
    /// messages and poll propagation for new ones.
    func beginBackgroundExecution(repository: ChatRepository, forcePoll: Bool = false) {
        // End any existing background task first
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }

        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "RetichatPoll") { [weak self, weak repository] in
            // Expiration — system is about to suspend us, which means iOS
            // will tear down all our TCP sockets and Reticulum links.
            // Mark the repository so the next foreground transition issues
            // a fresh PSYNC (any messages that arrived while we were
            // suspended would otherwise wait until the 5-minute timer fires).
            repository?.psyncNeededOnForeground = true
            guard let self else { return }
            self.releaseRNodesIfOff()
            if self.bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(self.bgTaskId)
                self.bgTaskId = .invalid
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }

            // Flush any outbound messages waiting in the queue
            repository.flushPendingMessages()

            // Poll propagation nodes for new messages
            repository.pollPropagationNode(force: forcePoll)

            // Give the Rust networking stack time to complete the request
            try? await Task.sleep(for: .seconds(20))

            // Poll again to catch responses that arrived during wait
            repository.pollPropagationNode(force: forcePoll)

            // Persist path table and ratchets to disk before suspension
            repository.persist()

            self.releaseRNodesIfOff()

            // End background task
            if self.bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(self.bgTaskId)
                self.bgTaskId = .invalid
            }
        }
    }

    func endBackgroundExecution() {
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
    }

    /// At the end of a background run, with "RNodes in the background" off:
    /// let the RNodes go, so that their traffic does not wake the suspended
    /// app (BluetoothRestoration.releasesRNodes). The app's return links them
    /// again (resumeAfterBackground).
    private func releaseRNodesIfOff() {
        guard BluetoothRestoration.releasesRNodes(appActive: UIApplication.shared.applicationState == .active,
                                                  backgroundEnabled: UserPreferences.shared.rnodeBackgroundEnabled) else { return }
        RNodeInterfaceCoordinator.shared.pauseForBackground()
    }
}

// MARK: - App

@main
struct RetichatApp: App {
    @UIApplicationDelegateAdaptor(RetichatAppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// Repository and ModelContainer are owned by the AppDelegate so they’re
    /// available during `didReceiveRemoteNotification` on cold launch.
    private var repository: ChatRepository { appDelegate.repository }
    private var modelContainer: ModelContainer { appDelegate.modelContainer }
    private var channelClient: RfedChannelClient { appDelegate.channelClient }

    var body: some Scene {
        WindowGroup("") {
            ContentView()
                .environmentObject(repository)
                .environmentObject(channelClient)
                .modelContainer(modelContainer)
                .onReceive(NotificationCenter.default.publisher(for: .rfedPushReceived)) { _ in
                    handleRfedPushReceived()
                }
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .onAppear {
                    // Channel labels: a local name leads, else the contact's
                    // name is the fallback (DISPLAY_NAMES.md §5.3).
                    channelClient.contactEntry = { [weak repo = repository] hash in
                        repo?.contactSharedName(for: hash)
                    }
                    channelClient.configure(
                        modelContext: modelContainer.mainContext,
                        identityHandle: 0,
                        ownHashHex: repository.ownHashHex
                    )
                    channelClient.start()
                    requestNotificationPermission()
                }
                .onReceive(repository.$serviceRunning) { running in
                    guard running, let client = repository.lxmfClient else { return }
                    channelClient.configure(
                        modelContext: modelContainer.mainContext,
                        identityHandle: client.identityHandle,
                        ownHashHex: repository.ownHashHex
                    )
                    channelClient.start()
                    // NOTE: Do NOT call ConnectionStateManager.openRfedNodeLink()
                    // here — `ConnectionStateManager.register(lxmfClient:)`
                    // already opened it during `finishStartService`. Calling
                    // again would be a no-op now that `app_link_open` is gated
                    // on PATH_REQUESTED, but it is also redundant signal noise
                    // in the startup log. The startup ordering is documented
                    // in `ChatRepository.finishStartService` (single sequenced
                    // path: identity → callbacks → connection-state register
                    // → publish → polling → notify → channelClient.start).
                }
        }
        // Whether a chat open on screen is seen (NotificationManager.chatOnScreen);
        // `initial`, so it holds from launch, not from the first phase change.
        .onChange(of: scenePhase, initial: true) { _, phase in
            NotificationManager.shared.appActive = phase == .active
        }
        // How a failed RNode setup is retried, and when an RNode stopped as
        // not answering is tried again (on being opened); `initial`, so it
        // holds from launch.
        .onChange(of: scenePhase, initial: true) { _, phase in
            RNodeInterfaceCoordinator.shared.setAppActive(phase == .active)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                // Stop any in-flight background task
                appDelegate.endBackgroundExecution()
                // RNodes let go for the background link again (a no-op when none was).
                RNodeInterfaceCoordinator.shared.resumeAfterBackground()

                // Clear badge when user opens the app
                NotificationManager.shared.clearAll()

                if !repository.serviceRunning {
                    Task { repository.startService() }
                } else {
                    // Import any messages the NSE delivered while backgrounded
                    repository.importNSEMessages()
                    channelClient.importNSEBlobs()
                    // Every foreground appearance issues a propagation-node
                    // sync via the normal LXMF path. Clear the suspension
                    // marker here as well so later transitions reflect fresh
                    // state rather than the previous background event.
                    repository.psyncNeededOnForeground = false
                    repository.pollPropagationNode(force: true)
                    // RFed's deferred distro queue drains through /distro/pull.
                    // pull() coalesces and is a no-op without a distro.
                    Task { await RfedDistroClient.shared.pull() }
                    // Re-establish path discovery for the active conversation (if any).
                    ConnectionStateManager.shared.onAppForeground()
                    // Re-open the persistent rfed node link.
                    ConnectionStateManager.shared.openRfedNodeLink()
                    // Note: lxmf.delivery is auto-announced by Transport's
                    // publish daemon on every interface up-edge and every
                    // 30 minutes — no explicit foreground re-announce needed.
                }
            case .background:
                // Do NOT close the rfed link here — rapid app-switching would
                // destroy an active link unnecessarily and force a slow
                // re-establishment on every return to foreground.  The link will
                // go STALE naturally after the keepalive timeout if the app stays
                // backgrounded long enough, and the reconnect handler will
                // re-establish it on the next rfed.link announce.
                // Request immediate background time (~30s) to flush outbound and poll.
                appDelegate.beginBackgroundExecution(repository: repository)
            default:
                break
            }
        }
    }

    @MainActor
    private func handleRfedPushReceived() {
        repository.importNSEMessages()
        channelClient.importNSEBlobs()

        if repository.serviceRunning {
            repository.pollPropagationNode(force: true)
            // Deferred distro blobs drain by /distro/pull. No-op without a distro.
            Task { await RfedDistroClient.shared.pull() }
        } else {
            repository.startService()
        }
    }

    // MARK: - Deep link: lxma://<hash>:<pubkey> / lxmf://<hash>

    private func handleDeepLink(_ url: URL) {
        guard let peer = IdentityShareFormat.parse(url.absoluteString) else { return }
        // A link to this device's or our distro's own address would open a
        // chat with ourselves (and, for the distro, send to our own fan-out).
        if repository.isOwnAddress(peer.destinationHashHex) {
            print("[Retichat] deep link to own address ignored")
            return
        }
        let chatId = repository.createDirectChat(
            destHash: peer.destinationHashHex,
            publicKey: peer.publicKey
        )
        NotificationCenter.default.post(
            name: .openChatFromNotification,
            object: chatId
        )
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        NotificationManager.shared.checkPermission { status in
            print("[APNs] notification auth status=\(status.rawValue)")
            switch status {
            case .notDetermined:
                NotificationManager.shared.requestPermission()
            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            default:
                print("[APNs] notification permission not granted (status=\(status.rawValue)); pushes will be dropped by the OS")
            }
        }
    }

}
