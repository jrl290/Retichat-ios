//
//  UserPreferences.swift
//  Retichat
//
//  UserDefaults wrapper mirroring Android SharedPreferences.
//

import Foundation
import CryptoKit
import Security

final class UserPreferences {
    static let shared = UserPreferences()
    /// The RFed node used when none is set, the one place the app takes it
    /// from. Settings shows it in the field rather than leaving the field
    /// blank over a hidden fallback. A node of RFed-spec-next's version 3
    /// (James, 2026-11-24: "Yes, default to a new node beside today's"):
    /// until that node runs beside today's on the NAS, the private test
    /// network's node stands in.
    static let defaultRfedNodeIdentityHash = "555b67301ca172f552768afb8c854654"

    /// Today's default node, of the old version: the node a device that
    /// moves from today's app told once to forget it (RfedNotifyRegistrar).
    static let todaysDefaultRfedNodeIdentityHash = "7e5ff856dc2aa0fbc9fc8831b62d2834"

    private let defaults = UserDefaults.standard

    private init() {
        // Until 2026-09-24 Settings saved copies of the rfed.notify and
        // lxmf.propagation hashes derived from the RFed node, and those copies
        // won over the node: a node changed any other way left them pointing
        // at the old one (the simulator, switched back from staging, sent every
        // propagated message to the staging node). Both are derived at use time
        // now; drop the copies so none can come back.
        defaults.removeObject(forKey: Keys.rfedNotifyHash)
        defaults.removeObject(forKey: Keys.lxmfPropagationHash)
        Self.migrateDisplayName(defaults)
    }

    /// DISPLAY_NAMES.md §5.4: the old single display name was sent inside
    /// messages, so it becomes the Message Display Name. The Announce
    /// Display Name starts empty; the channel name keeps its key.
    static func migrateDisplayName(_ defaults: UserDefaults) {
        guard let old = defaults.string(forKey: Keys.legacyDisplayName) else { return }
        if defaults.string(forKey: Keys.messageDisplayName) == nil {
            defaults.set(old, forKey: Keys.messageDisplayName)
        }
        defaults.removeObject(forKey: Keys.legacyDisplayName)
    }

    private enum Keys {
        /// Until 2026-09-27; moved to messageDisplayName at init.
        static let legacyDisplayName = "display_name"
        static let messageDisplayName = "message_display_name"
        static let announceDisplayName = "announce_display_name"
        static let channelDisplayName = "channel_display_name"
        static let contactNamesMigrated = "contact_names_migrated_v1"
        static let contactNamesPlaceholderPass = "contact_names_placeholder_pass_v1"
        static let closedGroupIds = "closed_group_ids"
        static let filteredInviteIds = "filtered_invite_ids"
        static let distroSiblings = "distro_siblings"
        static let distroLeftIds = "distro_left_ids"
        static let defaultTcpEnabled = "default_tcp_enabled"
        static let rtnodeBluetoothEnabled = "rtnode_bluetooth_enabled"
        static let meshWakeRelayHex = "mesh_wake_relay_hex"
        static let autoInterfaceEnabled = "auto_interface_enabled"
        static let dropAnnounces = "drop_announces"
        static let identityPath = "identity_path"
        /// No longer written; removed at init (see init).
        static let rfedNotifyHash = "rfed_notify_hash"
        static let apnsDeviceToken = "apns_device_token"
        /// No longer written; removed at init (see init).
        static let lxmfPropagationHash = "lxmf_propagation_hash"
        static let rfedNodeIdentityHash = "rfed_node_identity_hash"
        static let rfedLxmfPropOverride = "rfed_lxmf_prop_override"
        static let rfedBackupOn = "rfed_backup_on"
        static let rfedBackupAutomatic = "rfed_backup_automatic"
        static let rfedBackupNodeIdentityHash = "rfed_backup_node_identity_hash"
        static let rfedBackupKept = "rfed_backup_kept"
        static let filterStrangers = "filter_strangers"
        static let mutedChatIds = "muted_chat_ids"
        static let channelNotificationsOn = "channel_notifications_on"
        static let channelPushEnabled = "channel_push_enabled"
        /// Named for what it held until 2026-11-03, when each channel was
        /// last opened; those times place the channels as they stand, so
        /// they are kept (channelLastActive).
        static let channelLastActive = "channel_last_opened"
        static let distroContacts = "distro_contacts"
        static let backboneSkipList = "default_backbone_skip_list"
    }

    // MARK: - Display names (LXMF-rust/DISPLAY_NAMES.md)
    //
    // Three independent names, all empty by default; none falls back to
    // another (§1). Settings saves them cleaned (lxmf_display_name_clean), so
    // the screen shows exactly what goes out.

    /// Sent inside messages (field 0xD1), only to the people messaged (§4.1).
    var messageDisplayName: String {
        get { defaults.string(forKey: Keys.messageDisplayName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.messageDisplayName) }
    }

    /// PUBLIC: sent in this device's and the distro's announces to the whole
    /// network (§2.2). Empty = anonymous (the announce carries nil).
    var announceDisplayName: String {
        get { defaults.string(forKey: Keys.announceDisplayName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.announceDisplayName) }
    }

    /// Carried in channel posts by the §4.2 rule. Empty = posts carry no
    /// name; it never falls back to the Message Display Name.
    var channelDisplayName: String {
        get { defaults.string(forKey: Keys.channelDisplayName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.channelDisplayName) }
    }

    /// The one-time contact name migration (§5.4) has run.
    var contactNamesMigrated: Bool {
        get { defaults.bool(forKey: Keys.contactNamesMigrated) }
        set { defaults.set(newValue, forKey: Keys.contactNamesMigrated) }
    }

    /// The one-off second §5.4 pass has run (ChatRepository
    /// .remigrateContactNamesIfNeeded): stored names lose an old web node
    /// default and the old web announce suffix.
    var contactNamesPlaceholderPass: Bool {
        get { defaults.bool(forKey: Keys.contactNamesPlaceholderPass) }
        set { defaults.set(newValue, forKey: Keys.contactNamesPlaceholderPass) }
    }

    /// The groups the user declined or left, for good, oldest first
    /// (ClosedGroups, DeliveryPolicy.swift, keeps it bounded). A later
    /// invite to one of them is ignored.
    /// GROUPS-DISTRO-DESIGN.md §6.5: the group ids of invites to the distro that the privacy
    /// filter dropped (FilteredInvites, at most 64, oldest first). Their traffic is never held.
    var filteredInviteIds: [String] {
        get { defaults.stringArray(forKey: Keys.filteredInviteIds) ?? [] }
        set { defaults.set(newValue, forKey: Keys.filteredInviteIds) }
    }

    /// §9.1: distro → the user's other devices of it, learned from the 0xFD of what that
    /// distro signs (KnownSiblings).
    var distroSiblings: [String: [String]] {
        get { (defaults.dictionary(forKey: Keys.distroSiblings) as? [String: [String]]) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.distroSiblings) }
    }

    /// §10.2: distro → the group ids this device holds as left by that distro, most recent
    /// first, at most 32: the `left` of every group sync this device sends as it.
    var distroLeftIds: [String: [String]] {
        get { (defaults.dictionary(forKey: Keys.distroLeftIds) as? [String: [String]]) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.distroLeftIds) }
    }

    var closedGroupIds: [String] {
        get { defaults.stringArray(forKey: Keys.closedGroupIds) ?? [] }
        set { defaults.set(newValue, forKey: Keys.closedGroupIds) }
    }

    /// When true (default) and no user-configured interfaces are present,
    /// three invisible fallback TCP backbones are injected at startup.
    /// Mirrors Android `PREF_KEY_DEFAULT_TCP`.
    var defaultTcpEnabled: Bool {
        get { defaults.object(forKey: Keys.defaultTcpEnabled) != nil ? defaults.bool(forKey: Keys.defaultTcpEnabled) : true }
        set { defaults.set(newValue, forKey: Keys.defaultTcpEnabled) }
    }

    /// Default backbones that failed their start-up test, by "host:port",
    /// with when (seconds since 1970). DefaultEndpointManager skips them for
    /// a day (FallbackBackbones.skipSeconds).
    var backboneSkipList: [String: Double] {
        get { (defaults.dictionary(forKey: Keys.backboneSkipList) as? [String: Double]) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.backboneSkipList) }
    }

    /// When true, Retichat links over Bluetooth to any RTNode in range, with
    /// no other configuration (RTNodeBluetoothCoordinator). Off by default
    /// (James, 2026-09-29): a user who never turns it on sees no Bluetooth
    /// permission prompt and nothing scans, because the coordinator, and with
    /// it the CBCentralManager that asks, is only started when this is true.
    var rtnodeBluetoothEnabled: Bool {
        get { Self.rtnodeBluetoothEnabled(defaults) }
        set { defaults.set(newValue, forKey: Keys.rtnodeBluetoothEnabled) }
    }

    /// The saved switch; false when it was never set. Settings saves it as a
    /// Bool, so a value the user chose, on or off, is what is read back.
    static func rtnodeBluetoothEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.rtnodeBluetoothEnabled) != nil
            ? defaults.bool(forKey: Keys.rtnodeBluetoothEnabled) : false
    }

    /// The device's own RFed Notify relay (MeshWake.swift) as last registered
    /// with the RFed node, so it can be unregistered once no Bluetooth radio
    /// is configured or the node changes; nil when none is registered.
    var meshWakeRelayHex: String? {
        get { defaults.string(forKey: Keys.meshWakeRelayHex) }
        set { defaults.set(newValue, forKey: Keys.meshWakeRelayHex) }
    }

    /// When the wake address was last announced through the radios (§6.5:
    /// once a day at most), seconds since 1970.
    var meshWakeAnnouncedAt: Double {
        get { defaults.double(forKey: "rfed_wake_announced_at") }
        set { defaults.set(newValue, forKey: "rfed_wake_announced_at") }
    }

    /// The push token's old-form removal was proved by the bridge (RFed §11.4):
    /// the new form may go. Until then the removal goes at each start.
    var rfedOldTokenRemoved: Bool {
        get { defaults.bool(forKey: "rfed_old_token_removed") }
        set { defaults.set(newValue, forKey: "rfed_old_token_removed") }
    }

    /// How many starts have sent the push token's old-form removal (RFed
    /// §11.4, item 23): the first, and one more at the next start when it was
    /// not proved; never a third.
    var rfedOldTokenRemovalSends: Int {
        get { defaults.integer(forKey: "rfed_old_token_removal_sends") }
        set { defaults.set(newValue, forKey: "rfed_old_token_removal_sends") }
    }

    /// The old-form removal is done with (RFed §11.4): proved by the bridge,
    /// or sent at two starts with no proof, after which the token goes in the
    /// new form anyway (James, 2026-11-24: "Yes, register anyway").
    var rfedOldTokenRemovalDone: Bool { rfedOldTokenRemoved || rfedOldTokenRemovalSends >= 2 }

    /// The old-version node was told once to forget this device (RFed §11.4).
    var rfedOldNodeTold: Bool {
        get { defaults.bool(forKey: "rfed_old_node_told") }
        set { defaults.set(newValue, forKey: "rfed_old_node_told") }
    }

    /// When true, the stack runs an AutoInterface: it finds other Reticulum
    /// devices on the same Wi-Fi or Ethernet network and talks to them
    /// directly (James, 2026-10-19). A built-in interface that can't be
    /// removed, off by default; read at stack start (generateConfig), only
    /// where it can work (LocalNetworkPermission.multicastAvailable).
    var autoInterfaceEnabled: Bool {
        get { Self.autoInterfaceEnabled(defaults) }
        set { defaults.set(newValue, forKey: Keys.autoInterfaceEnabled) }
    }

    /// The saved switch; false when it was never set.
    static func autoInterfaceEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.autoInterfaceEnabled) != nil
            ? defaults.bool(forKey: Keys.autoInterfaceEnabled) : false
    }

    var dropAnnounces: Bool {
        get { defaults.object(forKey: Keys.dropAnnounces) != nil ? defaults.bool(forKey: Keys.dropAnnounces) : true }
        set { defaults.set(newValue, forKey: Keys.dropAnnounces) }
    }

    var identityPath: String? {
        get { defaults.string(forKey: Keys.identityPath) }
        set { defaults.set(newValue, forKey: Keys.identityPath) }
    }

    /// Runtime RFed notify-register destination, derived from the RFed node
    /// in use, so it always follows the node.
    ///
    /// After the rfed.notify aspect split this is the canonical probe used
    /// for UI reachability indicators and as the target for the register
    /// op. Unregister derives its own hash via `["notify", "unregister"]`.
    var effectiveRfedNotifyHash: String {
        Self.rnsDestHash(identityHashHex: effectiveRfedNodeIdentityHash,
                         app: "rfed", aspects: ["notify", "register"]) ?? ""
    }



    /// Last known APNs device token (hex string). Stored for re-registration on launch.
    var apnsDeviceToken: String {
        get { defaults.string(forKey: Keys.apnsDeviceToken) ?? "" }
        set { defaults.set(newValue, forKey: Keys.apnsDeviceToken) }
    }

    /// Runtime LXMF propagation destination, tried first on every poll cycle
    /// (the built-in rotated pool follows on failure): the Settings override
    /// when one is set, otherwise derived from the RFed node in use, at the
    /// moment it is asked for, so it always follows the node (Android
    /// ChatRepository.selectPropagationNode derives it the same way).
    var effectiveLxmfPropagationHash: String {
        let override = Self.normalizedHex(rfedLxmfPropOverride)
        if !override.isEmpty { return override }
        return rfedDerivedLxmfPropagationHash
    }

    /// The RFed node's own lxmf.propagation, derived from the RFed identity in use whatever
    /// the Settings override says, or "" when it cannot be derived. The one node the distro
    /// sync proof goes to: its three-element upload is for RFed alone, and any other node, an
    /// override among them, gets LXMF's two (RFed SPEC §17.13; DISTRO-SYNC-PROOF-DESIGN.md
    /// §5.4). The node in use is the backup node while the backup is activated
    /// (RFed-spec-next RFed.md §7.3: LXMF goes to the node this device is linked to).
    var rfedDerivedLxmfPropagationHash: String {
        Self.rnsDestHash(identityHashHex: rfedNodeInUse,
                         app: "lxmf", aspects: ["propagation"]) ?? ""
    }

    /// 32-char hex public identity hash of the RFed node.
    /// Capability destination hashes (rfed.notify, rfed.channel, rfed.delivery,
    /// lxmf.propagation) are derived automatically from this value.
    var rfedNodeIdentityHash: String {
        get { defaults.string(forKey: Keys.rfedNodeIdentityHash) ?? "" }
        set { defaults.set(newValue, forKey: Keys.rfedNodeIdentityHash) }
    }

    /// Runtime RFed identity hash: the one saved in Settings, or the default
    /// when none is saved.
    var effectiveRfedNodeIdentityHash: String {
        let configured = Self.normalizedHex(rfedNodeIdentityHash)
        if !configured.isEmpty { return configured }
        return Self.defaultRfedNodeIdentityHash
    }

    /// Optional override for the LXMF propagation hash.
    /// When empty, the lxmf.propagation hash is derived from rfedNodeIdentityHash.
    var rfedLxmfPropOverride: String {
        get { defaults.string(forKey: Keys.rfedLxmfPropOverride) ?? "" }
        set { defaults.set(newValue, forKey: Keys.rfedLxmfPropOverride) }
    }

    // MARK: - The backup node (RFed-spec-next RFed.md §7; app-links APPS-NEW-PROTOCOL-PLAN.md §7)

    /// Settings' "Backup Node" switch: on by default (§7: "Backup is on by
    /// default at both ends"). Off, the device registers at no second node.
    var rfedBackupOn: Bool {
        get { Self.rfedBackupOn(defaults) }
        set { defaults.set(newValue, forKey: Keys.rfedBackupOn) }
    }

    /// The saved switch; true when it was never set.
    static func rfedBackupOn(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.rfedBackupOn) != nil ? defaults.bool(forKey: Keys.rfedBackupOn) : true
    }

    /// Settings' "Automatic Backup Node", on by default: the backup is the
    /// node the RFed node names when asked (`/backup`; James, 2026-11-25),
    /// kept as `RfedBackupKept.automatic`. Off: the user's choice.
    var rfedBackupAutomatic: Bool {
        get { Self.rfedBackupAutomatic(defaults) }
        set { defaults.set(newValue, forKey: Keys.rfedBackupAutomatic) }
    }

    /// The saved switch; true when it was never set.
    static func rfedBackupAutomatic(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.rfedBackupAutomatic) != nil ? defaults.bool(forKey: Keys.rfedBackupAutomatic) : true
    }

    /// Settings' "Backup RFed Node": the backup node the user chose, 32 hex,
    /// used with "Automatic Backup Node" off; "" none.
    var rfedBackupNodeIdentityHash: String {
        get { defaults.string(forKey: Keys.rfedBackupNodeIdentityHash) ?? "" }
        set { defaults.set(Self.normalizedHex(newValue), forKey: Keys.rfedBackupNodeIdentityHash) }
    }

    /// What the app keeps of its backup across restarts (RfedBackup).
    var rfedBackupKept: RfedBackupKept {
        get {
            guard let data = defaults.data(forKey: Keys.rfedBackupKept),
                  let kept = try? JSONDecoder().decode(RfedBackupKept.self, from: data) else { return RfedBackupKept() }
            return kept
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Keys.rfedBackupKept) }
    }

    /// The backup node in use as backup: the node home named, or the user's
    /// choice; never the home node; "" while backup is off or none is known
    /// (§7.3).
    var effectiveRfedBackupNodeIdentityHash: String {
        Self.backupNode(on: rfedBackupOn, automatic: rfedBackupAutomatic, chosen: rfedBackupNodeIdentityHash,
                        named: rfedBackupKept.automatic, home: effectiveRfedNodeIdentityHash)
    }

    /// The backup node serves this device in this run (RfedBackup): its home
    /// node was found down at a start or a wake, or a wake named the backup.
    /// Not kept: each start links home first (RFed-spec-next RFed.md §7.3).
    var rfedBackupServing = false

    /// The node this device is served by: its backup node while the backup
    /// serves, else its home node (§7.3). Posts, Distro Sync, registrations,
    /// LXMF and the wakes go there.
    var rfedNodeInUse: String {
        Self.nodeInUse(home: effectiveRfedNodeIdentityHash, backup: effectiveRfedBackupNodeIdentityHash,
                       serving: rfedBackupServing)
    }

    /// The backup node (`effectiveRfedBackupNodeIdentityHash`), from what it
    /// is made of: with `automatic` on, the node home `named`; with it off,
    /// the user's choice (`chosen`); never `home`, none while `on` is false.
    nonisolated static func backupNode(on: Bool, automatic: Bool, chosen: String, named: String, home: String) -> String {
        guard on else { return "" }
        let normal = { (hex: String) in hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let candidate = normal(automatic ? named : chosen)
        guard candidate.count == 32, candidate.allSatisfy(\.isHexDigit), candidate != normal(home) else { return "" }
        return candidate
    }

    /// The node in use (`rfedNodeInUse`): `backup` while it is known and
    /// `serving`, else `home`.
    nonisolated static func nodeInUse(home: String, backup: String, serving: Bool) -> String {
        let normal = { (hex: String) in hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return serving && !normal(backup).isEmpty ? normal(backup) : normal(home)
    }

    /// When true, incoming messages from senders not in the contact allowlist
    /// are silently dropped.  Contacts are allowlisted when explicitly added
    /// via "New Chat" or QR scan.  Defaults to true (block strangers).
    var filterStrangers: Bool {
        get { defaults.object(forKey: Keys.filterStrangers) != nil ? defaults.bool(forKey: Keys.filterStrangers) : true }
        set {
            let changed = newValue != filterStrangers
            defaults.set(newValue, forKey: Keys.filterStrangers)
            // The NSE's group file says whether the filter is on (GROUPS-DISTRO-DESIGN.md §6.7):
            // ChatRepository writes it again on this, whoever changed the switch.
            if changed { NotificationCenter.default.post(name: UserPreferences.filterStrangersChanged, object: nil) }
        }
    }

    /// Posted when `filterStrangers` changes.
    static let filterStrangersChanged = Notification.Name("RetichatFilterStrangersChanged")

    /// Set of chat IDs for which notifications are silenced by the user.
    var mutedChatIds: Set<String> {
        get {
            let arr = defaults.stringArray(forKey: Keys.mutedChatIds) ?? []
            return Set(arr)
        }
        set { defaults.set(Array(newValue), forKey: Keys.mutedChatIds) }
    }

    func muteChat(_ chatId: String) {
        var ids = mutedChatIds
        ids.insert(chatId)
        mutedChatIds = ids
    }

    func unmuteChat(_ chatId: String) {
        var ids = mutedChatIds
        ids.remove(chatId)
        mutedChatIds = ids
    }

    func isChatMuted(_ chatId: String) -> Bool {
        mutedChatIds.contains(chatId)
    }

    /// Set of channel IDs for which notifications are enabled.
    /// Channels are opt-in (default off); add a channel ID here to enable notifications.
    var channelNotificationsOn: Set<String> {
        get {
            let arr = defaults.stringArray(forKey: Keys.channelNotificationsOn) ?? []
            return Set(arr)
        }
        set { defaults.set(Array(newValue), forKey: Keys.channelNotificationsOn) }
    }

    func enableChannelNotifications(_ channelId: String) {
        var ids = channelNotificationsOn
        ids.insert(channelId)
        channelNotificationsOn = ids
    }

    func disableChannelNotifications(_ channelId: String) {
        var ids = channelNotificationsOn
        ids.remove(channelId)
        channelNotificationsOn = ids
    }

    func isChannelNotificationsEnabled(_ channelId: String) -> Bool {
        channelNotificationsOn.contains(channelId)
    }

    /// Set of channel IDs for which push wakeups are enabled.
    /// When enabled, the device registers with rfed.notify so a silent push is fired
    /// for every new channel message (waking the app to pull it).
    /// Defaults to ON when a channel is joined.
    var channelPushEnabled: Set<String> {
        get {
            let arr = defaults.stringArray(forKey: Keys.channelPushEnabled) ?? []
            return Set(arr)
        }
        set { defaults.set(Array(newValue), forKey: Keys.channelPushEnabled) }
    }

    func enableChannelPush(_ channelId: String) {
        var ids = channelPushEnabled
        ids.insert(channelId)
        channelPushEnabled = ids
    }

    func disableChannelPush(_ channelId: String) {
        var ids = channelPushEnabled
        ids.remove(channelId)
        channelPushEnabled = ids
    }

    func isChannelPushEnabled(_ channelId: String) -> Bool {
        channelPushEnabled.contains(channelId)
    }

    // MARK: - Distro contacts

    /// Destination hashes (lowercase hex) whose lxmf.delivery announce carried
    /// the distro flag SF_RFED_DISTRO (RFed SPEC §17.10). Written ONLY from that
    /// announce flag (ChatRepository.handleAnnounce), never from lxma:// links:
    /// a link carries a key, not distro-ness. A send to one of these goes
    /// PROPAGATED at once. Android UserPreferences.kt:186-193.
    func isDistroContact(_ hex: String) -> Bool {
        (defaults.stringArray(forKey: Keys.distroContacts) ?? []).contains(hex.lowercased())
    }

    func setDistroContact(_ hex: String, _ isDistro: Bool) {
        let key = hex.lowercased()
        var set = Set(defaults.stringArray(forKey: Keys.distroContacts) ?? [])
        if isDistro { set.insert(key) } else { set.remove(key) }
        defaults.set(Array(set).sorted(), forKey: Keys.distroContacts)
    }

    /// When each channel was last active, in **seconds** (Apple epoch): a
    /// post sent from it, or one that came in while it was open (James,
    /// 2026-11-03; ChannelActivity). `ChatListView` places a channel by it,
    /// so opening a channel with nothing new, or posts that come in while it
    /// is not open, leave it in its place. Until then it was when each
    /// channel was last opened, and the list placed a channel by that;
    /// those times carry on, so every channel starts where it stands.
    var channelLastActive: [String: Double] {
        get {
            let raw = defaults.dictionary(forKey: Keys.channelLastActive) as? [String: Double] ?? [:]
            // Migrate legacy ms-encoded values written before the unit switch.
            // Anything > 1e11 cannot be a seconds-epoch value (year 5138+).
            var migrated = raw
            var changed = false
            for (k, v) in raw where v > 1e11 {
                migrated[k] = v / 1000.0
                changed = true
            }
            if changed {
                defaults.set(migrated, forKey: Keys.channelLastActive)
            }
            return migrated
        }
        set { defaults.set(newValue, forKey: Keys.channelLastActive) }
    }

    /// The channel was active: a post was sent from it, or one came in
    /// while it was open. It moves to the top of the chat list.
    func markChannelActive(_ channelId: String, at time: Double = Date().timeIntervalSince1970) {
        channelLastActive = ChannelActivity.marked(channelLastActive, channelId: channelId, at: time)
    }

    /// Places each channel the chat list has no time for yet at its newest
    /// post's time (RfedChannelClient.channels, on every change).
    func placeNewChannels(lastMessageTimes: [String: Double]) {
        if let placed = ChannelActivity.placingNew(channelLastActive, lastMessageTimes: lastMessageTimes) {
            channelLastActive = placed
        }
    }

    /// A channel left: joined again, it is placed as a channel just joined.
    func forgetChannelActivity(_ channelId: String) {
        var times = channelLastActive
        if times.removeValue(forKey: channelId) != nil { channelLastActive = times }
    }

    static func normalizedHex(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func normalizedAspectSegments(app: String, aspects: [String]) -> [String] {
        let normalizedApp = app.trimmingCharacters(in: .whitespacesAndNewlines)
        var segments = aspects
            .flatMap { $0.split(whereSeparator: { $0 == "." || $0 == "," }) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if segments.first == normalizedApp {
            segments.removeFirst()
        }

        return segments
    }

    private static func rnsDestHash(identityHashHex: String, app: String, aspects: [String]) -> String? {
        let hex = normalizedHex(identityHashHex)
        guard hex.count == 32, let identityBytes = Data(hexString: hex) else { return nil }
        let name = ([app] + normalizedAspectSegments(app: app, aspects: aspects)).joined(separator: ".")
        let nameHashFull = SHA256.hash(data: Data(name.utf8))
        let nameHashTrunc = Data(nameHashFull.prefix(10))
        let material = nameHashTrunc + identityBytes
        let destHashFull = SHA256.hash(data: material)
        return Data(destHashFull.prefix(16)).hexString
    }
}

// MARK: - Offline use of a distro address (RFed SPEC §17.15)

/// Read and written off the main actor (DistroOffline's queue, the Settings switch), so they
/// go to UserDefaults directly, under keys of their own.
extension UserPreferences {
    private nonisolated static let distroOfflineKey = "distro_offline_enabled"
    private nonisolated static let distroDirectRandomPrefix = "distro_direct_random:"
    private nonisolated static let distroDirectKeptPrefix = "distro_direct_kept:"
    private nonisolated static let distroContactsKey = "distro_contacts"
    private nonisolated static let distroDirectLock = NSLock()

    /// Offline use of the distro address (RFed SPEC §17.15): while this is on and the device
    /// can reach neither RFed nor the internet, it holds an offline address of its own and
    /// announces it on its mesh connections, so senders nearby can reach it directly. Off by
    /// default; it may stay on.
    nonisolated static var distroOfflineEnabled: Bool {
        UserDefaults.standard.bool(forKey: distroOfflineKey)
    }

    nonisolated static func setDistroOfflineEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: distroOfflineKey)
    }

    /// This device's random part for the distro `distroHex` (§17.15): 16 lowercase hex
    /// characters from 8 random bytes, made the first time and kept, so its offline address
    /// stays the same across offline periods and restarts. Nil when 8 random bytes could not
    /// be had: an address that would change at the next start is never held.
    nonisolated static func distroOfflineRandom(distroHex: String) -> String? {
        distroDirectLock.lock(); defer { distroDirectLock.unlock() }
        let key = distroDirectRandomPrefix + distroHex.lowercased()
        // 16 lowercase hex characters (DistroOfflineRules.isRandomPart, written out: this file stands alone in its tests).
        if let kept = UserDefaults.standard.string(forKey: key), kept.utf8.count == 16,
           kept.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return kept }
        var bytes = [UInt8](repeating: 0, count: 8)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let random = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(random, forKey: key)
        return random
    }

    /// The random parts of `distroHex`'s offline addresses this device keeps as a sender (§17.15).
    nonisolated static func distroOfflineKept(distroHex: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: distroDirectKeptPrefix + distroHex.lowercased()) ?? [])
    }

    /// Keep `random` as an offline address of `distroHex`; false when it was kept already.
    nonisolated static func keepDistroOfflineAddress(distroHex: String, random: String) -> Bool {
        distroDirectLock.lock(); defer { distroDirectLock.unlock() }
        let key = distroDirectKeptPrefix + distroHex.lowercased()
        var kept = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        guard kept.insert(random).inserted else { return false }
        UserDefaults.standard.set(kept.sorted(), forKey: key)
        return true
    }

    /// `isDistroContact`, off the main actor: the distro flag a past announce of `hex` carried.
    nonisolated static func isDistroContactKnown(_ hex: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: distroContactsKey) ?? []).contains(hex.lowercased())
    }

    /// Every address whose past announce carried the distro flag, off the main actor: the
    /// distros a sender watches for at start (§17.15).
    nonisolated static func knownDistroContacts() -> [String] {
        (UserDefaults.standard.stringArray(forKey: distroContactsKey) ?? []).map { $0.lowercased() }
    }
}

// MARK: - What the app keeps of its backup (RFed-spec-next RFed.md §7.3)

/// This device's registrations as its backup node is to hold them: the home
/// node's lists (§3.2, lists 1 to 3), the channels with their wake flags, the
/// Distro, the relays. What was last brought to the backup is kept in this form.
nonisolated struct RfedBackupLists: Codable, Equatable, Sendable {
    /// Channel hash → its wake flag.
    var channels: [String: Bool] = [:]
    /// Distro Addresses, sorted.
    var distros: [String] = []
    /// "wake address/bridge", "-" for no bridge, sorted.
    var relays: [String] = []

    init(channels: [String: Bool] = [:], distros: [String] = [], relays: [String] = []) {
        self.channels = channels
        self.distros = distros.sorted()
        self.relays = relays.sorted()
    }

    /// From the forms the hello's differences take (RfedHello): channels
    /// `[hex, wake]`, relays `[wake address, bridge or NSNull]`.
    init(channelRows: [[Any]], distros: [String], relayRows: [[Any]]) {
        var channels: [String: Bool] = [:]
        for row in channelRows where row.count == 2 {
            if let hex = row[0] as? String { channels[hex.lowercased()] = row[1] as? Bool ?? false }
        }
        let relays = relayRows.compactMap { row -> String? in
            guard row.count == 2, let wake = row[0] as? String else { return nil }
            return wake.lowercased() + "/" + ((row[1] as? String)?.lowercased() ?? "-")
        }
        self.init(channels: channels, distros: distros.map { $0.lowercased() }, relays: relays)
    }
}

/// What the app keeps of its backup across restarts (app-links
/// APPS-NEW-PROTOCOL-PLAN.md §7, stage 7), beside Settings' switch and the
/// user's choice. RfedBackup reads and writes it.
nonisolated struct RfedBackupKept: Codable, Equatable, Sendable {
    /// The node home named as the backup (`/backup`), once taken; "" none.
    var automatic = ""
    /// The backup's registration is active (§7.1), as far as the hellos this
    /// device said there go: from an active hello said there until a silent
    /// one is accepted there with no other hello to it in flight after it.
    var activated = false
    /// An active hello was accepted at the backup since its registration was
    /// last silent: hellos there carry no `since` (§3.2, "nil at any other time").
    var activationAnswered = false
    /// What waits at the backup is still to be pulled: its registration was
    /// active, and the pull after its silent hello has not run (§7.3, "Back").
    var backOwed = false
    /// When the device last heard from its home node, an answer or a push on
    /// its link there: seconds since 1970, 0 when it never has.
    var homeHeardAt: Double = 0
    /// What was last brought to the backup, the node it was brought to, and
    /// the time of that hello.
    var brought: RfedBackupLists? = nil
    var broughtTo = ""
    var broughtAt: Double = 0
    /// The nodes given up whose `/forget` is still to go, each with whether
    /// its hello there is active (§7.3: "active or silent as it was there").
    var givenUp: [String: Bool] = [:]
}
