import Combine
import Foundation
import UIKit

// MARK: - Public value types (bound by the Identity screen)

/// RFed-side state of this device's distro enrolment, for the Identity
/// screen's status line (Android IdentityScreen.kt:146-152).
nonisolated struct DistroRegistrationStatus: Equatable, Sendable {
    var registered = false
    var announced = false
    var lastError: String? = nil
    var lastPullCount = 0
}

/// Another of our devices offering this one its distro identity (SPEC §17.9).
nonisolated struct DistroTransferOffer: Equatable, Identifiable, Sendable {
    /// Unique per offer, so a newer offer from the same device is a new alert.
    let id: UUID
    /// 32 hex, lowercase: the sending device's lxmf.delivery address.
    let fromHashHex: String
    /// 128 hex, lowercase.
    let privateKeyHex: String
    /// A distro was held when the offer arrived. Offers for the key already
    /// held never become an offer at all.
    let replacesCurrent: Bool
}

// BEGIN DistroInbound
// Foundation only, with Retichat/Bridge/LxmfFields.swift,
// Retichat/Services/DeliveryPolicy.swift and Retichat/Services/DistroGroupSync.swift:
// tests/DistroAttachmentsTests.swift and tests/DistroGroupsTests.swift compile this
// block on their own.

/// A decrypted distro message, ready to be stored as an inbound DM from
/// whoever sent it (Android ChatRepository.onDistroMessageReceived).
nonisolated struct DistroMessage: Sendable {
    let sourceHash: Data
    let title: String
    let content: String
    let timestamp: Double
    /// The message's LXMF fields map (payload element 3) as msgpack, the
    /// bytes the sender packed: the unwrap JSON's "fields". nil when the
    /// payload has no fields map. Decoded on the main actor by
    /// DistroMessageStore, with the decoder a direct message's fields go
    /// through, so the attachments (0x05) reach the bubble.
    var fields: Data? = nil
    /// The sender's 0xD1 (DISPLAY_NAMES.md §2.1) as the unwrap reports it,
    /// before the §5.2 rules, which ChatRepository applies.
    var displayName: DisplayNames.NameField = .absent
    /// 0 signature validated, 1 source unknown, 2 invalid.
    var unverifiedReason: Int = 2
    /// Pulled by the NSE, which already showed it: stored without a second
    /// notification (review of 793a542).
    var shownByNSE = false
    /// The message's LXMF hash, as the unwrap says it (64 hex): stored beside
    /// the derived id, so a reaction to it finds it (REACTIONS-DESIGN.md §5.1).
    var hash: String? = nil
    /// The blob's transient id, the id RFed's wake names it by: its
    /// notification is posted under it (NotificationIds).
    var transientId: Data? = nil
}

nonisolated extension DistroMessage {
    /// The message an unwrap reports. `sourceHash` is `parsed.source_hash`,
    /// already checked by the caller.
    init(unwrapped parsed: DistroUnwrapped, sourceHash: Data, shownByNSE: Bool) {
        self.init(sourceHash: sourceHash, title: parsed.title ?? "",
                  content: parsed.content ?? "",
                  timestamp: parsed.timestamp,
                  fields: parsed.fieldsRaw,
                  displayName: parsed.nameField,
                  unverifiedReason: parsed.reason,
                  shownByNSE: shownByNSE,
                  hash: parsed.hash)
    }
}

/// retichat_distro_unwrap's JSON: lxmf_rust distro::DistroMessage::to_json,
/// the one definition the Android bridge returns too. The NSE reads its own
/// copy of the keys it shows (NSEDistroPull.Unwrapped).
nonisolated struct DistroUnwrapped: Decodable, Sendable {
    let source_hash: String
    let timestamp: Double
    let title: String?
    let content: String?
    let is_delivery_notification: Bool
    let ticket: String?
    let distro_transfer_key: String?
    /// SPEC §17.11: 0xFC when the marker is present and 32 hex, else nil.
    let sent_to: String?
    /// SPEC §17.11: non-nil exactly when the marker is present ("" when
    /// 0xFD is missing). Optional so an older FFI build still decodes.
    let sent_by: String?
    /// DISPLAY_NAMES.md §5.2: the sender's 0xD1 (0 absent, 1 clear,
    /// 2 name) and the signature result that decides whether to take it.
    let display_name_state: Int?
    let display_name: String?
    let signature_validated: Bool?
    let unverified_reason: Int?
    /// The LXMF fields map as msgpack, in standard base64 with padding
    /// (RFC 4648 §4); null when the payload has no fields map ("gA==" for
    /// an empty one). Optional so an older FFI build, which has no such
    /// key, still decodes.
    let fields: String?
    /// GROUPS-DISTRO-DESIGN.md §7 (LXMF-rust to_json_with_receipt). Optional so an
    /// older FFI build still decodes; without them every message takes the path it
    /// took before. `hash`: the LXMF message hash, 64 lowercase hex (LXMF.py's, as
    /// received).
    var hash: String? = nil
    /// A GROUP_ID entry in either form, of any type, and no distro marker: routes the
    /// message to the group branch (§6.1), so a malformed id is dropped there.
    var has_group_id: Bool? = nil
    /// GROUP_ID when it is 32 hex characters (lowercased), else null.
    var group_id: String? = nil
    var group_action: String? = nil
    var group_name: String? = nil
    /// Non-null exactly when fields[0xFB] is "rfed.distro.group" (§10).
    var group_sync: DistroGroupSync.Reading? = nil
    /// The receipt's key: an accept's or leave's own 64-byte key when it binds to the
    /// source, 128 lowercase hex.
    var sender_key: String? = nil
    /// The receipt's packed message for an accept or leave of at most 2144 bytes
    /// (`blob[0:16] | plaintext`), standard base64: the creator's kept copy (§12.2).
    var packed: String? = nil

    /// `fields` as the msgpack bytes; nil when null, absent or not base64.
    var fieldsRaw: Data? {
        fields.flatMap { Data(base64Encoded: $0) }
    }
    var nameField: DisplayNames.NameField {
        DisplayNames.distroNameField(state: display_name_state, name: display_name)
    }
    var reason: Int {
        DisplayNames.distroReason(validated: signature_validated, unverifiedReason: unverified_reason)
    }
    var senderKeyData: Data? {
        guard let hex = sender_key, hex.count == 128 else { return nil }
        var out = Data(capacity: 64)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(byte)
            i = j
        }
        return out
    }
    var packedData: Data? { packed.flatMap { Data(base64Encoded: $0) } }

    /// Where the message goes after the unwrap and the §17.12 branch
    /// (GROUPS-DISTRO-DESIGN.md §6.1).
    var groupRoute: DistroGroupRoute {
        if group_sync != nil {
            guard let h = DistroGroupSync.messageHash(hash) else { return .dropped("a group sync without its LXMF hash") }
            return .groupSync(hash: h)
        }
        guard has_group_id == true else { return .other }
        guard let h = DistroGroupSync.messageHash(hash) else { return .dropped("a group message without its LXMF hash") }
        guard let id = DeliveryPolicy.hash(group_id?.lowercased()) else {
            return .dropped("its GROUP_ID is not 32 hex characters")
        }
        return .group(hash: h, groupId: id)
    }
}

/// GROUPS-DISTRO-DESIGN.md §6.1, steps 1 and 2, after the §17.12 branch: the
/// group sync and group messages are judged on their LXMF hash (`gsync:`/`grp:`),
/// ahead of the generic `src:ts` seen key, and a group message is never a DM.
nonisolated enum DistroGroupRoute: Equatable, Sendable {
    /// fields[0xFB] is "rfed.distro.group".
    case groupSync(hash: String)
    /// A GROUP_ID in either form and no distro marker.
    case group(hash: String, groupId: String)
    /// A group message or sync the branch cannot key or name: dropped there, with a
    /// log line, never a DM.
    case dropped(String)
    /// Neither: the generic seen key, then today's order.
    case other
}

/// What ChatRepository.handleDistroMessage stores for a distro message: its
/// text and the attachments its fields carry, decoded by LxmfFieldsDecoder
/// as a direct message's are (handleIncomingMessage, importNSEMessages), so
/// a photo sent to the distro shows as the same bubble as one sent to this
/// device. The placeholder stands in only when there is neither text nor an
/// attachment to store: fields the decoder does not read as attachments
/// (it reads 0x05, FIELD_IMAGE 0x06 and FIELD_AUDIO 0x07), or an unwrap from
/// an FFI build without "fields".
///
/// Main actor in the app (the module's default isolation), where
/// LxmfFieldsDecoder runs.
enum DistroMessageStore {
    static let unavailablePlaceholder = "[Attachment not available via the distro address]"

    static func stored(_ m: DistroMessage) -> (content: String, attachments: [(filename: String, data: Data)]) {
        let attachments = LxmfFieldsDecoder.decode(m.fields ?? Data()).attachments
        var content = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if content.isEmpty && attachments.isEmpty {
            content = unavailablePlaceholder
        }
        return (content, attachments)
    }
}
// END DistroInbound

/// A message a SIBLING device sent as the distro, reported to this device by
/// its sent copy (RFed SPEC §17.11), ready to be stored as an outgoing DM.
/// Already checked: signed by our own distro, not our own echo, recipient a
/// 32-hex address.
nonisolated struct DistroSentCopy: Sendable {
    /// The distro's lxmf.delivery hash: the stored message's sender ("me").
    let distroHash: Data
    /// 32 hex, lowercase: the conversation the message belongs to.
    let recipientHex: String
    let title: String
    let content: String
    /// The copy's LXMF timestamp.
    let timestamp: Double
    /// The copy's fields as msgpack (the unwrap's "fields"): its SENT_HASH (0xD1 key 12) and,
    /// for a reaction, M's 0x40 (REACTIONS-DESIGN.md §5.2). nil from an FFI build without them.
    var fields: Data? = nil
}

/// Speaks RFed's distro protocol on behalf of this device.
///
/// Mirrors Android service/RfedDistroClient.kt and the web client's
/// `_registerDistro`, `_publishDistroAnnounce`, `_unregisterDistro`,
/// `_pullDistroMessages` and `_handleDistroBlob` (Retichat-js app.js). Every
/// request is one on the node's rfed.link (RfedLink.swift, RFed-spec Link.md):
/// `/distro/register`, `/distro/announce`, `/distro/pull` and
/// `/distro/unregister`. Every payload and the blob decrypt come from
/// `lxmf_rust::distro` via the FFI — those are wire formats shared with
/// Android, not rewritten here.
///
/// Where fan-out arrives: pushed on the same rfed.link, as `/lxmf/delivery`
/// (ChatRepository routes it here) or `/delivery` with the distro's prefix
/// (RfedChannelClient), answered with whether it is held; a `/notify` wake
/// and every fresh link's stream open drain what RFed deferred with
/// `/distro/pull`.
///
/// No retry loops and no timers (DESIGN_PRINCIPLES.md §3-§5): a registration
/// that cannot run is re-tried once when `rfed.distro.register`'s AppLink
/// next becomes ACTIVE — an existing event edge.
@MainActor
final class RfedDistroClient: ObservableObject {

    static let shared = RfedDistroClient()

    /// The destinations are unusable only for a set RFed node identity hash that is not
    /// 32 hex characters (an unset one is the default).
    private static let noNode = "the RFed node identity hash set here is not 32 hex characters"

    /// nil = no distro loaded.
    @Published private(set) var distro: DistroInfo?
    @Published private(set) var status = DistroRegistrationStatus()
    /// One slot; the newest offer wins (Android pendingTransfer).
    @Published private(set) var pendingTransfer: DistroTransferOffer?
    /// One-shot user-facing outcome; DistroNoticeCoordinator shows it above
    /// every sheet, then calls clearNotice().
    @Published private(set) var notice: String?
    /// A distro key is stored but will not load (DistroManager `.undecodable`).
    /// Generate/Import back it up before replacing it.
    @Published private(set) var storedKeyUnreadable = false

    var hasDistro: Bool { distro != nil }

    /// The Keychain has said what this device holds (DistroManager.isSettled): a
    /// distro or none. False before it is read and while it cannot be (a background
    /// launch before the first unlock), when `distro == nil` says nothing.
    @Published private(set) var distroSettled = false

    /// Sink for decrypted distro messages (ChatRepository.handleDistroMessage).
    /// A blob is recorded as seen only once this has taken it.
    var onMessage: ((DistroMessage) -> Void)?

    /// Sink for siblings' sent copies (ChatRepository.handleDistroSentCopy),
    /// recorded as seen under the same rule as onMessage.
    var onSentCopy: ((DistroSentCopy) -> Void)?

    /// Sink for a channel membership message (RFed SPEC §17.12), with rules 1 and
    /// 2's facts: the source is our distro, and its LXMF signature is the distro's
    /// (RfedChannelClient.handleDistroChannelSync). True when it is held (applied,
    /// our own echo, stale, or kept until the channel list is loaded): recorded as
    /// seen. False when it is dropped (rules 1, 2 and 4): not recorded, so a later
    /// copy is judged again.
    var onChannelSync: ((DistroChannelSync.Marker, _ fromDistro: Bool, _ signedByDistro: Bool) -> Bool)?

    /// Sink for a group sync G (SPEC §17.14; ChatRepository.handleDistroGroupSync): true
    /// when it is kept (applied, or the device's own echo), so its `gsync:` key is recorded;
    /// false when it is dropped or held until its group is joined here
    /// (GROUPS-DISTRO-DESIGN.md §6.2, §11.1).
    var onGroupSync: ((DistroGroupSyncArrival) -> Bool)?

    /// Sink for a group message to the distro (ChatRepository.handleDistroGroupArrival): true
    /// when it is kept (applied or stored), so its `grp:` key is recorded; false when it is
    /// dropped or held (§6.2).
    var onGroup: ((DistroGroupArrival) -> Bool)?

    /// The 0xFD of a sync the distro signed that this device accepted (a §17.11 copy, a
    /// §17.12 message): another device of the user's distro, a known sibling
    /// (GROUPS-DISTRO-DESIGN.md §9.1). The group sync's are learned by its own sink.
    var onSiblingSeen: ((_ byHex: String, _ distroHex: String) -> Void)?

    /// Up to this many `/rfed/pull` rounds per pull (Android PULL_ROUNDS_MAX).
    private static let pullRoundsMax = 8

    /// Serial queue for blob unwrap + dedup, off the main actor.
    nonisolated static let blobQueue = DispatchQueue(label: "distro.blob", qos: .utility)
    nonisolated private static let seen = DistroSeenStore()

    // MARK: - Private state

    private var client: LxmfClient?

    /// Bumped by stop, forget and adopt. Every await re-checks it, so a
    /// register or pull that finishes after the world changed drops its result.
    private var epoch: UInt64 = 0

    /// The (distro handle, epoch) an operation was started for.
    private struct RegKey: Equatable {
        let handle: UInt64
        let epoch: UInt64
    }

    private var registeredKey: RegKey?
    private var registerTask: Task<Void, Never>?
    private var registerTaskKey: RegKey?
    /// Set only when genuinely new work (a different key) arrived while a
    /// register was in flight.
    private var registerAgain = false
    /// Forget is draining an in-flight register and unregistering; nothing
    /// may start a new register meanwhile.
    private var forgetInProgress = false
    private var pullTask: Task<DistroFirst.PullOutcome, Never>?
    private var pullTaskKey: RegKey?
    /// The node the pull in flight is at (the backup's when home is back, RfedBackup).
    private var pullTaskNode: String?
    private var protectedDataObserver: NSObjectProtocol?

    private init() {
        // Event edge for a background launch before first unlock: the
        // Keychain item (AfterFirstUnlock) is unreadable until then, and
        // DistroManager leaves the state `.unavailable` rather than "absent".
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let me = RfedDistroClient.shared
                await me.reloadFromKeychain()
                me.registerIfNeeded()
            }
        }
        // Load at launch so the Identity screen shows the distro before the
        // stack is up. Keychain work runs detached, never on the main actor.
        Task { @MainActor [weak self] in
            await self?.reloadFromKeychain()
        }
    }

    // MARK: - Destinations

    /// The RFed node: every distro operation is a request on its rfed.link
    /// (RFed-spec Link.md; RfedLink.swift), the backup's in its place while
    /// the backup is activated (RfedLink.serving, RFed-spec-next RFed.md §7.3).
    private var rfedNode: String {
        UserPreferences.shared.effectiveRfedNodeIdentityHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The node's rfed.link destination, where the distro registers, pulls and
    /// unregisters, and where the NSE pulls.
    private var registerDestHex: String {
        RfedChannelClient.rfedDestHash(identityHashHex: rfedNode, app: "rfed", aspects: ["link"])
    }

    /// The RFed node's destinations the NSE can seed its path to rfed.link
    /// from, as ConnectionStateManager does for the app.
    private var pullRouteSources: [String] {
        let identityHex = UserPreferences.shared.effectiveRfedNodeIdentityHash
        guard !identityHex.isEmpty else { return [] }
        return [
            RfedChannelClient.rfedDestHash(identityHashHex: identityHex, app: "rfed", aspects: ["node"]),
            RfedChannelClient.rfedDestHash(identityHashHex: identityHex, app: "lxmf", aspects: ["propagation"]),
        ].filter { $0.count == 32 }
    }

    // MARK: - Helpers

    private func currentKey() -> RegKey? {
        let h = DistroManager.shared.handle
        return h == 0 ? nil : RegKey(handle: h, epoch: epoch)
    }

    private func isCurrent(_ k: RegKey) -> Bool {
        client != nil && k.epoch == epoch && DistroManager.shared.handle == k.handle
    }

    private func refresh() {
        distro = DistroManager.shared.info()
        storedKeyUnreadable = DistroManager.shared.storedKeyUnreadable
        distroSettled = DistroManager.shared.isSettled
    }

    private func fail(_ k: RegKey, _ reason: String) {
        guard isCurrent(k) else { return }
        status.registered = false
        status.lastError = reason
        print("[Distro] \(reason)")
    }

    private func reloadFromKeychain() async {
        await Task.detached(priority: .utility) { DistroManager.shared.reloadIfNeeded() }.value
        refresh()
    }

    // MARK: - Stack lifecycle (ChatRepository)

    /// Load the key before anything can send or receive (Android StackRuntime
    /// 245-249: DistroManager.init precedes rfed.delivery and the router).
    func prepareForStackStart() async {
        await reloadFromKeychain()
    }

    /// After the stack and ConnectionStateManager are up. Nothing is sent
    /// now: the home node's hello says whether it still holds this device's
    /// registration under the Distro (RFed-spec-next RFed.md §3.2), and
    /// RfedHello brings the two in step (`atHello`).
    func onStackStarted(client: LxmfClient) {
        self.client = client
    }

    /// Before ConnectionStateManager.deregister (Android shutdownNow:324).
    /// In-flight register/pull tasks are NOT cancelled: they finish, see
    /// isCurrent == false and drop their results.
    func onStackStopped() {
        epoch &+= 1
        client = nil
        registeredKey = nil
        status = .init()
        registerAgain = false
        DistroTransferTracker.shared.clear()
    }

    // MARK: - Registration

    /// Enrol this device under the loaded distro at the home node, once per
    /// (key, stack run), when the node's hello did not list it: after an
    /// adopt, an import or a new Distro (§5.1). At a start the hello decides
    /// (`atHello`), so nothing goes before the home node's hello is in.
    ///
    /// One register in flight at a time — the web client's "NEVER REMOVE"
    /// `_registerDistro` guard: concurrent registrations over one link have
    /// wedged RFed before.
    func registerIfNeeded() {
        guard !forgetInProgress, client != nil, let k = currentKey() else { return }
        if registeredKey == k { return }
        guard RfedLink.shared.hellos[RfedLink.serving(rfedNode)] != nil else {
            print("[Distro] registration waits for the home node's hello")
            return
        }
        if registerTask != nil {
            if registerTaskKey != k { registerAgain = true }
            return
        }
        registerTaskKey = k
        registerTask = Task { [weak self] in
            guard let self else { return }
            await self.register(k, atHello: false)
            self.registerTask = nil
            self.registerTaskKey = nil
            if self.registerAgain {
                self.registerAgain = false
                self.registerIfNeeded()
            }
        }
    }

    /// What the hello of the home node, or of the backup node that holds the
    /// same registrations (RFed-spec-next RFed.md §7.1), says of the Distro
    /// (§3.2, list 2), brought in step at that node: registered there, or
    /// registered now; its announce handed in when the node holds none, or a
    /// day or more after the last there (§5.2); a registration under a Distro
    /// this device no longer holds removed. The pull is RfedHello's, after
    /// this. False when a request there was not taken.
    @discardableResult
    func atHello(node: String, listed: [String: Bool], unregister: [String]) async -> Bool {
        let node = RfedLink.normal(node)
        guard RfedBackup.shared.holdsHomeLists(node), client != nil else { return true }
        var ok = true
        for distro in unregister {
            let gone = await self.unregister(distroHex: distro, at: node)
            print("[Distro] the node listed a registration under \(distro.prefix(8)), not held here: \(gone ? "removed" : "not removed")")
            ok = ok && gone
        }
        guard !forgetInProgress, let k = currentKey(), let mine = DistroManager.shared.deliveryHashHex?.lowercased() else { return ok }
        guard let holdsAnnounce = listed[mine] else {
            return await register(k, atHello: true, at: node) && ok
        }
        // The node that serves this device is the one the Identity screen tells of.
        let serving = node == RfedLink.serving(rfedNode)
        if serving {
            registeredKey = k
            status.registered = true
            status.lastError = nil
            writePullRoute()
        }
        let dayGone = Date().timeIntervalSince(lastAnnounce(node: node)) >= 24 * 3600
        if !holdsAnnounce || dayGone {
            // A refused announce is not fatal (`publishAnnounce`): the next hello a day on hands one in.
            _ = await announceWithoutWaiting(k, at: node)
        } else if serving {
            status.announced = true
        }
        return ok
    }

    /// Register, then hand the node the Distro's announce; after an adopt or
    /// a new Distro, then pull. At a hello the pull is RfedHello's.
    ///
    /// RFed-spec-next RFed.md §5.1: `/distro/register` [the Distro's public
    /// key, its signature over this device's public key]; the link's identity
    /// is the device. The announce (§5.2) is what makes the address
    /// resolvable and marks it a Distro; the node only ever learns the Distro's
    /// public key, so it cannot make that announce itself. At `node`, the
    /// backup's (§7.3) at an in-step run; else at the node that serves this
    /// device. True when the node took the registration.
    @discardableResult
    private func register(_ k: RegKey, atHello: Bool, at node: String? = nil) async -> Bool {
        guard let client else { return false }
        let node = node ?? RfedLink.serving(rfedNode)
        let serving = node == RfedLink.serving(rfedNode)
        guard let devicePublicKey = RetichatBridge.shared.identityPublicKey(handle: client.identityHandle),
              let payload = RfedProtocol.distroRegister(distro: k.handle, devicePublicKey: devicePublicKey) else {
            fail(k, "register payload: \(RetichatBridge.shared.rnsLastError() ?? "unknown error")")
            return false
        }
        guard RfedLink.shared.status(nodeHex: node) == 3 else {
            // Not an error: the next link's hello registers (atHello).
            RfedLink.shared.ensure(nodeHex: node)
            print("[Distro] register waits for the home node's next hello")
            return false
        }
        let resp = await RfedLink.shared.request(nodeHex: node, path: "/distro/register", payload: payload)
        guard isCurrent(k) else {
            print("[Distro] register result dropped: superseded")
            return false
        }
        let verdict = RfedProtocol.accepted("/distro/register", resp)
        guard verdict.ok else {
            // A refusal, or no answer, waits for the next hello: sending
            // again at once would be a retry loop.
            if serving { fail(k, "registration: \(verdict.reason ?? "no answer")") }
            else { print("[Distro] registration at \(node.prefix(8)): \(verdict.reason ?? "no answer")") }
            return false
        }
        guard serving else {
            print("[Distro] registered at the backup node \(node.prefix(8))")
            _ = await announceWithoutWaiting(k, at: node)
            return true
        }
        registeredKey = k
        status.registered = true
        status.lastError = nil
        print("[Distro] registered with RFed")
        writePullRoute()
        // The backup holds the same registrations (RfedBackup, §7.3).
        if !atHello { RfedBackup.shared.registrationsChanged() }
        guard await announceWithoutWaiting(k, at: node) else { return true }
        if !atHello {
            // Whatever waits for a Distro just adopted: the announce's answer
            // is the readiness event (DESIGN_PRINCIPLES.md §5, §7).
            await pull()
        }
        return true
    }

    /// Where the NSE pulls from when a push comes for the distro, and the
    /// node destinations it seeds that path from.
    private func writePullRoute() {
        PendingNotification.writeDistroPullRoute(PendingNotification.DistroPullRoute(
            destination: registerDestHex, sources: pullRouteSources))
    }

    /// Where the time of `lastAnnounce` is kept. A new key with the version
    /// that stamps the announce, so each node is handed one at its next hello.
    /// The old key, "rfed_distro_announced_", would have it wait up to a day.
    private func lastAnnounceKey(node: String) -> String { "rfed_distro_announced_stamped_\(node)" }

    /// When this device last handed the home node a Distro announce (§5.2).
    private func lastAnnounce(node: String) -> Date {
        Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: lastAnnounceKey(node: node)))
    }

    /// Hand the node a new announce of the Distro Address (§5.2), carrying
    /// the Announce Display Name (DISPLAY_NAMES.md §2.2) in today's app_data:
    /// at `node`, the backup's at an in-step run (§7.3), else at the node that
    /// serves this device. false when none could be made or the result was
    /// superseded; a refusal at the serving node is recorded in status.
    private func publishAnnounce(_ k: RegKey, at node: String? = nil) async -> Bool {
        let node = node ?? RfedLink.serving(rfedNode)
        let serving = node == RfedLink.serving(rfedNode)
        let announceName = UserPreferences.shared.announceDisplayName
        // Off the main thread: the Distro's first announce waits for its network stamp.
        let made = await Task.detached(priority: .userInitiated) { () -> Result<Data, DistroOutboxFailure> in
            guard let appData = RfedProtocol.distroAppData(announceName: announceName),
                  let announce = RfedProtocol.distroAnnounce(distro: k.handle, appData: appData, ratchet: nil) else {
                return .failure(DistroOutboxFailure(message: DistroMessageFFI.rnsLastError()))
            }
            return .success(announce)
        }.value
        guard isCurrent(k) else {
            print("[Distro] announce dropped: superseded")
            return false
        }
        let announce: Data
        switch made {
        case .success(let data): announce = data
        case .failure(let failure):
            status.announced = false
            status.lastError = "announce payload: \(failure.message)"
            print("[Distro] \(status.lastError ?? "")")
            return false
        }
        let aresp = await RfedLink.shared.request(nodeHex: node, path: "/distro/announce", payload: announce)
        guard isCurrent(k) else {
            print("[Distro] announce result dropped: superseded")
            return false
        }
        let verdict = RfedProtocol.accepted("/distro/announce", aresp)
        if verdict.ok {
            if serving { status.announced = true }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAnnounceKey(node: node))
            print("[Distro] RFed \(node.prefix(8)) accepted the Distro's announce")
        } else {
            // Not fatal: registration stands and fan-out still works for anyone
            // who already holds a path; new senders cannot resolve the address.
            let said = "Distro announce: \(verdict.reason ?? "no answer")"
            if serving {
                status.announced = false
                status.lastError = said
            }
            print("[Distro] \(said)")
        }
        return true
    }

    /// `publishAnnounce` for a caller with more to do, such as the pulls after
    /// a hello. The Distro's first announce waits seconds for its network
    /// stamp, so then it goes by itself, to the backup node too.
    private func announceWithoutWaiting(_ k: RegKey, at node: String) async -> Bool {
        guard RfedProtocol.distroAnnounceWaits(distro: k.handle) else { return await publishAnnounce(k, at: node) }
        if node == RfedLink.serving(rfedNode) { republishAnnounce() }
        return true
    }

    /// The Announce Display Name changed (Settings): the Distro's announce
    /// is made here and handed to RFed, so hand RFed a new one now, as every
    /// delivery destination must carry the change (§2.2, RFed §5.2 "whenever
    /// what the announce says changes"). Only once registered for this stack
    /// run: a registration still to come sends the new name itself. The
    /// backup node gets it at an in-step run, whose hello finds its last
    /// announce there out of date (RfedBackup, §7.3).
    func republishAnnounce() {
        guard let k = currentKey(), registeredKey == k else { return }
        let backup = UserPreferences.shared.effectiveRfedBackupNodeIdentityHash
        if !backup.isEmpty { UserDefaults.standard.removeObject(forKey: lastAnnounceKey(node: backup)) }
        Task { [weak self] in
            _ = await self?.publishAnnounce(k)
            RfedBackup.shared.announceChanged()
        }
    }

    /// `/distro/unregister` [Distro Address] (§5.1) at the home node, for the
    /// Distro of `handle`. True only when RFed affirmed it.
    private func unregister(handle: UInt64) async -> Bool {
        var hash = [UInt8](repeating: 0, count: 16)
        guard retichat_distro_delivery_hash(handle, &hash, 16) == 16 else {
            print("[Distro] unregister: no Distro Address for the handle")
            return false
        }
        return await unregister(distroHex: Data(hash).hexString)
    }

    /// At `node`, the backup's at an in-step run (§7.3); else at the node
    /// that serves this device.
    private func unregister(distroHex: String, at node: String? = nil) async -> Bool {
        guard let payload = RfedProtocol.request(["path": "/distro/unregister", "distro": distroHex]) else { return false }
        let resp = await RfedLink.shared.request(nodeHex: node ?? rfedNode, path: "/distro/unregister", payload: payload)
        return RfedProtocol.accepted("/distro/unregister", resp).ok
    }

    // MARK: - Deferred delivery

    /// Drain blobs RFed held for this device (SPEC §17.8; Android kt:132-153).
    ///
    /// Concurrent callers share one in-flight pull for the current key. A
    /// pull started for a superseded key (stop, forget, replace) stops at its
    /// next await and is not shared, so a new key's pull is never swallowed.
    /// A no-op without a distro or a running stack. Returns the number of
    /// blobs received.
    @discardableResult
    func pull() async -> Int {
        await pullOutcome().blobs
    }

    /// What waits at `nodeHex` for the Distros, pulled there: the backup's
    /// queue when home is back, a node's given up before its `/forget`
    /// (RFed-spec-next RFed.md §7.3). Returns the number of blobs received.
    @discardableResult
    func pull(nodeHex: String) async -> Int {
        await pullOutcome(at: RfedLink.normal(nodeHex)).blobs
    }

    /// `pull`, with how it ended (DistroFirst.PullOutcome): at `node`, else at
    /// the node that serves this device.
    func pullOutcome(at node: String? = nil) async -> DistroFirst.PullOutcome {
        let node = node ?? RfedLink.serving(rfedNode)
        if let running = pullTask, let rk = pullTaskKey, isCurrent(rk), pullTaskNode == node {
            return await running.value
        }
        guard client != nil else { return .init(blobs: 0, unfinished: "the stack is not started", morePending: false) }
        guard let k = currentKey() else { return .init(blobs: 0, unfinished: "no distro held", morePending: false) }
        guard let dest = Data(hexString: registerDestHex), dest.count == 16 else {
            print("[Distro] pull: \(Self.noNode)")
            return .init(blobs: 0, unfinished: Self.noNode, morePending: false)
        }
        let task = Task { [weak self] () -> DistroFirst.PullOutcome in
            guard let self else { return .init(blobs: 0, unfinished: "the distro client is gone", morePending: false) }
            return await self.runPull(k, dest, at: node)
        }
        pullTask = task
        pullTaskKey = k
        pullTaskNode = node
        let outcome = await task.value
        if pullTask == task {
            pullTask = nil
            pullTaskKey = nil
            pullTaskNode = nil
        }
        return outcome
    }

    /// Returns once every blob ingested before the call has been unwrapped on
    /// `blobQueue` (serial) and its main-actor hand-off has run: the barrier
    /// is queued behind them on both, so it is their completion signal, not a
    /// wait for time to pass (DESIGN_PRINCIPLES §5).
    nonisolated static func ingested() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            blobQueue.async {
                Task { @MainActor in done.resume() }
            }
        }
    }

    /// Rounds are sequential and awaited, never concurrent, each a request
    /// on rfed.link, which identified as this device (the pull
    /// authenticates by link identity, Link.md "Identify"), at `rfedNode`:
    /// the node that serves this device, or the one a pull names.
    private func runPull(_ k: RegKey, _ dest: Data, at rfedNode: String) async -> DistroFirst.PullOutcome {
        var total = 0
        var unfinished: String?
        var more = false
        // One run: a link this device doesn't hold stays up from page to page.
        await RfedLink.shared.holding(nodeHexes: [rfedNode]) {
            for round in 1...Self.pullRoundsMax {
                guard isCurrent(k) else {
                    // Said, never silent: until 2026-10-10 a superseded pull broke off without a word.
                    unfinished = "cancelled: the stack stopped or the distro changed before round \(round)"
                    print("[Distro] pull \(unfinished ?? "")")
                    break
                }
                // §5.4: `/distro/pull`, answered [true, [message, ...], more]:
                // every Distro's at once, each message from its Distro Address.
                guard let request = RfedProtocol.request(["path": "/distro/pull"]) else { break }
                let resp = await RfedLink.shared.request(nodeHex: rfedNode, path: "/distro/pull", payload: request)
                guard isCurrent(k) else {
                    // A stop (Settings, the stack's restart), a forget or an adopt while
                    // the round waited: cancelled by it, not failed (the truth rule), and
                    // what came back is not used, as before; now it is said.
                    let what = resp.map { "its answer (\($0.count) bytes) is not used" } ?? "no answer had come"
                    unfinished = "cancelled: the stack stopped or the distro changed while round \(round) waited for RFed"
                    print("[Distro] pull round \(round): \(unfinished ?? ""); \(what)")
                    break
                }
                guard let resp else {
                    // No answer, which is not "link not reachable" when the link was up
                    // and the request went unanswered (until 2026-10-10 it said that).
                    unfinished = "no answer from RFed (no link inside 5 s, or the request went unanswered)"
                    status.lastError = "RFed pull: no answer"
                    print("[Distro] pull round \(round): \(unfinished ?? "")")
                    break
                }
                guard let page = RfedProtocol.page("/distro/pull", resp) else {
                    let reason = RfedProtocol.accepted("/distro/pull", resp).reason ?? "an unreadable answer"
                    status.lastError = "RFed pull refused: \(reason)"
                    unfinished = "refused (\(reason))"
                    print("[Distro] pull round \(round): \(status.lastError ?? "")")
                    break
                }
                print("[Distro] pull round \(round): got \(page.items.count) message(s), more=\(page.more)")
                // Each message starts with its Distro Address (dest(16)|encrypted).
                for message in page.items { Self.ingestBlob(message) }
                total += page.items.count
                more = page.more
                if status.lastError?.hasPrefix("RFed pull") == true { status.lastError = nil }
                if !page.more { break }
            }
        }
        if isCurrent(k) { status.lastPullCount = total }
        if isCurrent(k), unfinished == nil, !more {
            // Drained: what this device took at its offline address and RFed did not bring goes
            // now (RFed SPEC §17.15, after the pull). Queued behind the pull's own blobs, which
            // say what RFed brought.
            Self.blobQueue.async { DistroOutboxRuntime.pulled() }
        }
        return .init(blobs: total, unfinished: unfinished, morePending: unfinished == nil && more)
    }

    // MARK: - Inbound

    private nonisolated enum Inbound: Sendable {
        case transfer(fromHex: String, keyHex: String)
        case notification
        case message(DistroMessage)
        /// Carries the sent marker (SPEC §17.11); judged on the main actor,
        /// where this device's own address is known.
        case sentCopy(SentCopyCandidate)
        /// Carries the membership marker (SPEC §17.12); rules 1-6 are judged on the
        /// main actor, where the channel list is.
        case channelSync(ChannelSyncCandidate)
        /// A group sync G (SPEC §17.14, GROUPS-DISTRO-DESIGN.md §11): judged on the main
        /// actor, where the groups are.
        case groupSync(DistroGroupSyncArrival)
        /// A group message to the distro (§6.1 step 2): admitted, handed to the group
        /// handler, or held (§6.5), on the main actor.
        case group(DistroGroupArrival)
    }

    private nonisolated struct ChannelSyncCandidate: Sendable {
        let marker: DistroChannelSync.Marker
        /// Rule 1: the unwrapped source is our distro.
        let fromDistro: Bool
        /// Rule 2: its LXMF signature is the distro's. Only a message from the distro can have it.
        let signedByDistro: Bool
    }

    private nonisolated struct SentCopyCandidate: Sendable {
        let source: Data
        /// Its LXMF signature validated (under the distro's key, for a copy from the distro).
        var signedByDistro = false
        /// Our distro's delivery hash, read with the handle that unwrapped it.
        let distroHex: String
        let sentTo: String?
        let sentBy: String
        let title: String
        let content: String
        let timestamp: Double
        /// The copy's fields (REACTIONS-DESIGN.md §5.2).
        var fields: Data? = nil
    }

    /// Handle one distro blob, from the propagation stream or a pull.
    /// `blob` = dest(16)|encrypted, where dest is the distro's lxmf.delivery
    /// hash. Safe from any thread.
    ///
    /// Unwrap and dedup run on `blobQueue`. The seen key is recorded only
    /// after the main-actor hand-off succeeds (fixes Android quirk 5, which
    /// marked a message seen before storing it). A copy that races through
    /// both the stream and a pull is caught by ChatRepository's msgId check.
    nonisolated static func ingestBlob(_ blob: Data, shownByNSE: Bool = false) {
        blobQueue.async { unwrapAndDeliver(blob, shownByNSE: shownByNSE) }
    }

    /// A blob pushed on rfed.link, on its link worker thread, which waits for
    /// the answer: true when this device now holds it (unwrapped and handed
    /// on, or held already), false when it was refused or rejected, is
    /// another distro's, or no distro is loaded. In order with the other
    /// blobs: the same serial queue. Android RfedDistroClient.handleBlob.
    nonisolated static func ingestBlobAnswering(_ blob: Data) -> Bool {
        blobQueue.sync { unwrapAndDeliver(blob, shownByNSE: false) }
    }

    /// Distro blobs the NSE pulled for a push while the app was not running
    /// (PendingNotification "Distro, for the NSE"): ingested as a pull of our
    /// own, so dedupe, sent copies and transfers are handled once, here. Left
    /// in the App Group until the distro is loaded: a blob ingested without
    /// it is dropped.
    nonisolated static func importNSEBlobs() {
        guard DistroManager.shared.handle != 0 else { return }
        let blobs = PendingNotification.readAndClearNSEDistroBlobs()
        guard !blobs.isEmpty else { return }
        print("[Distro] importing \(blobs.count) blob(s) the NSE pulled")
        for blob in blobs { ingestBlob(blob, shownByNSE: true) }
    }

    /// A copy that came to this device's offline address (RFed SPEC §17.15), its stamp
    /// already checked against the RFed node's cost: opened and kept as a blob from RFed
    /// is (`unwrapAndDeliver`), in order with them (the same serial queue), then owed to
    /// RFed as it came, so the distro's other devices get it, unless this device held it
    /// already. True when the device holds it afterwards, newly or already: the packet's
    /// proof, or the request's `held`. On the thread that waits for that answer.
    nonisolated static func takeDirect(sealed: Data, stamp: Data) -> Bool {
        blobQueue.sync {
            var opened: (hash: String, heldBefore: Bool, distroHex: String)?
            let held = unwrapAndDeliver(sealed, shownByNSE: false, receivedDirect: { parsed, srcHex, distroHex in
                let hash = parsed.hash ?? ""
                let heldBefore = seen.contains(DistroCodec.seenKey(sourceHex: srcHex, timestamp: parsed.timestamp))
                    || (hash.count == 64 && (seen.contains(DistroGroupSync.groupSeenKey(hashHex: hash))
                                             || seen.contains(DistroGroupSync.syncSeenKey(hashHex: hash))))
                opened = (hash, heldBefore, distroHex)
            })
            guard let opened else { return held }
            if !held {
                print("[Distro] a message received direct was not kept (§17.15)")
            } else if opened.heldBefore {
                print("[Distro] a message received direct was held already (§17.15): nothing more is owed for it")
            } else if opened.hash.count != 64 {
                print("[Distro] a message received direct has no LXMF hash: kept, and not copied to the distro's other devices (§17.15)")
            } else {
                Task { @MainActor in
                    guard let (distro, signer) = DistroManager.shared.signing(), distro.deliveryHashHex == opened.distroHex else {
                        print("[Distro] a message received direct is not owed: the distro that took it is no longer held (§17.15)")
                        return
                    }
                    await DistroOutboxRuntime.shared.oweDirect(distro: distro, signer: signer, msgHash: opened.hash,
                                                               sealed: sealed, stamp: stamp)
                }
            }
            return held
        }
    }

    /// True when the blob is held now (handed on, or seen already), false
    /// when it was refused, rejected, another distro's, or unreadable.
    /// `receivedDirect` is told what was opened, before it is routed, when the
    /// blob came to the offline address (`takeDirect`); a blob from RFed
    /// instead settles what is owed for it as received direct (§17.15).
    @discardableResult
    nonisolated private static func unwrapAndDeliver(
        _ blob: Data, shownByNSE: Bool,
        receivedDirect: ((DistroUnwrapped, String, String) -> Void)? = nil
    ) -> Bool {
        let h = DistroManager.shared.handle
        guard h != 0 else {
            print("[Distro] blob dropped: no distro loaded")
            return false
        }
        let distroHex = DistroManager.shared.deliveryHashHex ?? ""
        var outLen: UInt32 = 0
        let ptr = blob.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            retichat_distro_unwrap(h, raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                   UInt32(blob.count), &outLen)
        }
        guard let ptr else {
            // Read on this thread: the Rust error slot is thread-local.
            let error = DistroMessageFFI.rnsLastError()
            // A message that repeats a key (RFed SPEC §17.14 "Repeated keys") is refused whole by
            // the unwrap, which has logged it once already: nothing is stored, shown or applied,
            // and nothing more is said here.
            if !RepeatedKeys.isRefusal(error) {
                print("[Distro] unwrap rejected blob: \(error)")
            }
            return false
        }
        let json = Data(bytes: ptr, count: Int(outLen))
        rns_free_bytes(ptr, outLen)

        // Zero length is not an error: the blob was addressed to a different
        // distro, which a node may legitimately hand over.
        guard !json.isEmpty else { return false }
        guard let parsed = try? JSONDecoder().decode(DistroUnwrapped.self, from: json),
              let src = Data(hexString: parsed.source_hash), src.count == 16 else {
            print("[Distro] unwrap returned unreadable JSON (\(json.count) bytes)")
            return false
        }
        let srcHex = src.hexString
        if let receivedDirect {
            receivedDirect(parsed, srcHex, distroHex)
        } else if let hash = parsed.hash, hash.count == 64 {
            // RFed brought it: a copy of it this device took at its offline address is owed to
            // RFed no more (RFed SPEC §17.15).
            DistroOutboxRuntime.brought(hash)
        }

        // RFed SPEC §17.12: a channel membership message from another device of this
        // distro. Read before the generic fan-out dedupe and before the delivery-
        // notification test below, which C also passes: it carries an empty 0x0C and
        // no content so that clients older than §17.12 drop it. It is judged on its
        // own repeat key: every C has source D and empty content, so the generic key
        // (source and timestamp) would drop the second of two siblings' Cs made in
        // the same instant, and the devices would end in different states.
        if let marker = DistroChannelSync.read(parsed.fieldsRaw) {
            let key = DistroChannelSync.repeatKey(sourceHex: srcHex, timestamp: parsed.timestamp, marker: marker)
            guard !seen.contains(key) else {
                print("[Distro] duplicate membership message from \(srcHex.prefix(8)) — skipped")
                return true
            }
            let fromDistro = !distroHex.isEmpty && srcHex == distroHex
            let candidate = ChannelSyncCandidate(marker: marker, fromDistro: fromDistro,
                                                 signedByDistro: fromDistro && (parsed.signature_validated ?? false))
            Task { @MainActor in
                let held = RfedDistroClient.shared.deliver(.channelSync(candidate))
                // Only a message held is recorded as seen: a dropped one is judged again.
                if held { blobQueue.async { seen.record(key) } }
            }
            return true
        }

        // GROUPS-DISTRO-DESIGN.md §6.1-§6.2: the group sync (SPEC §17.14) and group
        // messages, each judged on its LXMF hash, here, before the generic `src:ts` key:
        // web invite chunks share one `src:ts`, and every group sync has source D and
        // no content. A key is recorded only when `deliver` reports the message kept
        // (applied or stored), never for one dropped (judged again on its next copy) or
        // held until its group is joined here (judged as a new arrival when replayed).
        switch parsed.groupRoute {
        case .groupSync(let hash):
            let key = DistroGroupSync.syncSeenKey(hashHex: hash)
            // §11.1 rule 0: a repeat is dropped silently.
            guard !seen.contains(key) else { return true }
            let arrival = DistroGroupSyncArrival(
                blob: blob, hash: hash, sourceHex: srcHex, distroHex: distroHex,
                signatureValidated: parsed.signature_validated ?? false,
                reading: parsed.group_sync ?? DistroGroupSync.Reading())
            Task { @MainActor in
                let kept = RfedDistroClient.shared.deliver(.groupSync(arrival))
                if kept { blobQueue.async { seen.record(key) } }
            }
            return true
        case .group(let hash, let groupId):
            let key = DistroGroupSync.groupSeenKey(hashHex: hash)
            guard !seen.contains(key) else {
                print("[Distro] duplicate group message \(hash.prefix(8)) from \(srcHex.prefix(8)) — skipped")
                return true
            }
            let arrival = DistroGroupArrival(
                blob: blob, hash: hash, sourceHex: srcHex, groupId: groupId,
                title: parsed.title ?? "", content: parsed.content ?? "", timestamp: parsed.timestamp,
                fieldsRaw: parsed.fieldsRaw, displayName: parsed.nameField,
                unverifiedReason: parsed.reason, signatureValidated: parsed.signature_validated ?? false,
                senderKey: parsed.senderKeyData, packed: parsed.packedData)
            Task { @MainActor in
                let kept = RfedDistroClient.shared.deliver(.group(arrival))
                if kept { blobQueue.async { seen.record(key) } }
            }
            return true
        case .dropped(let why):
            print("[Distro] group message from \(srcHex.prefix(8)) dropped: \(why) (never a direct message)")
            return false
        case .other:
            break
        }

        let key = DistroCodec.seenKey(sourceHex: srcHex, timestamp: parsed.timestamp)
        guard !seen.contains(key) else { return true }

        let inbound: Inbound
        if let transfer = parsed.distro_transfer_key, !transfer.isEmpty {
            // An offer to act on, not a message to display.
            inbound = .transfer(fromHex: srcHex, keyHex: transfer)
        } else if let sentBy = parsed.sent_by {
            // SPEC §17.11 sent copy. unwrap_blob sets sent_by whenever the
            // marker is present (sent_to only when 0xFC is 32 hex), so a copy
            // with a bad recipient is still recognised here and dropped,
            // never shown as a message from the distro.
            inbound = .sentCopy(SentCopyCandidate(
                source: src, signedByDistro: srcHex == distroHex && (parsed.signature_validated ?? false),
                distroHex: distroHex, sentTo: parsed.sent_to, sentBy: sentBy,
                title: parsed.title ?? "", content: parsed.content ?? "",
                timestamp: parsed.timestamp, fields: parsed.fieldsRaw))
        } else if parsed.is_delivery_notification {
            // This device signs as the distro, so recipients' delivery
            // notifications come back via fan-out. Storing them posts empty bubbles.
            inbound = .notification
        } else if let type = LxmfFieldsDecoder.decode(parsed.fieldsRaw ?? Data()).distroControlType {
            // A Distro control message no branch above took (a channel join or leave without
            // its 0xFC, a transfer without its key, a kind a later build adds) is no message:
            // dropped with a line, as the web drops it. Until 2026-10-24 it was filed as a DM
            // or as "[Attachment not available via the distro address]".
            print("[Distro] Distro control message \(type) from \(srcHex.prefix(8)) is no kind this build acts on — dropped, not a message")
            return false
        } else {
            // Carries the fields: ChatRepository stores the attachments.
            var message = DistroMessage(unwrapped: parsed, sourceHash: src, shownByNSE: shownByNSE)
            message.transientId = NotificationIds.transientId(of: blob)
            inbound = .message(message)
        }

        Task { @MainActor in
            let handed = RfedDistroClient.shared.deliver(inbound)
            if handed { blobQueue.async { seen.record(key) } }
        }
        return true
    }

    private func deliver(_ inbound: Inbound) -> Bool {
        switch inbound {
        case .transfer(let fromHex, let keyHex):
            offerTransfer(fromHashHex: fromHex, privateKeyHex: keyHex)
            return true
        case .notification:
            return true
        case .message(let m):
            guard let onMessage else {
                print("[Distro] no message sink; not recorded")
                return false
            }
            onMessage(m)
            return true
        case .sentCopy(let c):
            return deliverSentCopy(c)
        case .channelSync(let c):
            guard let onChannelSync else {
                print("[Distro] no channel-sync sink; not recorded")
                return false
            }
            let held = onChannelSync(c.marker, c.fromDistro, c.signedByDistro)
            if held, c.fromDistro, c.signedByDistro, let d = DistroManager.shared.deliveryHashHex {
                onSiblingSeen?(c.marker.byHex, d)
            }
            return held
        case .groupSync(let g):
            guard let onGroupSync else {
                print("[Distro] no group-sync sink; not recorded")
                return false
            }
            return onGroupSync(g)
        case .group(let g):
            guard let onGroup else {
                print("[Distro] no group sink; not recorded")
                return false
            }
            return onGroup(g)
        }
    }

    /// SPEC §17.11 receive rules. Every drop returns true so the copy is
    /// recorded as seen and a later pull does not bring it back; only a copy
    /// with nowhere to go yet (no stack, no sink) stays unrecorded.
    private func deliverSentCopy(_ c: SentCopyCandidate) -> Bool {
        // The echo test needs this device's own lxmf.delivery address.
        guard let ownHex = client?.destHashHex else {
            print("[Distro] sent copy: stack not running; not recorded")
            return false
        }
        switch DistroCodec.sentCopyDisposition(
            sourceHex: c.source.hexString, distroHex: c.distroHex,
            sentTo: c.sentTo, sentBy: c.sentBy, ownDeviceHex: ownHex) {
        case .foreignSource:
            // Only the distro key can produce a genuine copy; anyone else
            // using the marker would be filing words into our conversations.
            print("[Distro] sent copy from \(c.source.hexString.prefix(8)) ignored: not our distro")
            return true
        case .ownEcho:
            // This device sent it; the original bubble is already there.
            return true
        case .malformedRecipient:
            print("[Distro] sent copy from device \(c.sentBy.prefix(8)) dropped: recipient (0xFC) is not a 32-hex address")
            return true
        case .store(let recipientHex):
            guard let onSentCopy else {
                print("[Distro] no sent-copy sink; not recorded")
                return false
            }
            if c.signedByDistro { onSiblingSeen?(c.sentBy, c.distroHex) }
            onSentCopy(DistroSentCopy(distroHash: c.source, recipientHex: recipientHex,
                                      title: c.title, content: c.content, timestamp: c.timestamp,
                                      fields: c.fields))
            return true
        }
    }

    // MARK: - Identity transfer (receive)

    /// Surface another device's distro offer (Android kt:195-203). Called for
    /// a transfer arriving by fan-out, by direct LXMF, or via the NSE import.
    ///
    /// Like Android and the web, offers are gated only by the user's answer to
    /// the dialog — nothing here trusts the sender.
    func offerTransfer(fromHashHex: String, privateKeyHex: String) {
        guard let key = DistroCodec.parsePrivateKey(privateKeyHex) else {
            print("[Distro] transfer from \(fromHashHex.prefix(8)) ignored: not a distro private key")
            return
        }
        let hex = key.hexString
        if hex == DistroManager.shared.exportHex() {
            print("[Distro] transfer from \(fromHashHex.prefix(8)) ignored: already hold this distro")
            return
        }
        // The DIRECT and propagated copies of one transfer both arrive.
        if pendingTransfer?.privateKeyHex == hex { return }
        pendingTransfer = DistroTransferOffer(
            id: UUID(), fromHashHex: fromHashHex.lowercased(), privateKeyHex: hex,
            replacesCurrent: hasDistro)
        print("[Distro] transfer offered by \(fromHashHex.prefix(8)) replacesCurrent=\(hasDistro)")
    }

    /// Clears the offer; on accept, imports the key and registers it, then
    /// reports the outcome via `notice`. The distro being replaced is NOT
    /// unregistered from RFed (Android resolveTransfer and web parity).
    func resolveTransfer(accept: Bool) {
        let offer = pendingTransfer
        pendingTransfer = nil
        guard accept, let offer else { return }
        Task { [weak self] in
            guard let self else { return }
            let r = await self.importKey(offer.privateKeyHex)
            self.notice = (r == .ok) ? "Distro identity imported" : "Could not import the distro identity"
        }
    }

    // MARK: - Identity screen actions

    func generate() async -> DistroKeyResult {
        let r = await Task.detached(priority: .userInitiated) { DistroManager.shared.generate() }.value
        adopted(r)
        return r
    }

    /// Accepts rfed-distro-private-key://, rfed-distro-id:// or bare 128-hex
    /// (any case; a trailing "/" is ignored).
    func importKey(_ text: String) async -> DistroKeyResult {
        let r = await Task.detached(priority: .userInitiated) { DistroManager.shared.importText(text) }.value
        adopted(r)
        return r
    }

    private func adopted(_ r: DistroKeyResult) {
        guard r == .ok else { return }
        epoch &+= 1
        registeredKey = nil
        status = .init()
        refresh()
        registerIfNeeded()
    }

    /// Unregister from RFed, then delete the key (Android IdentityScreen.kt:
    /// 221-237). Returns true only when RFed confirmed the unregister; the
    /// key is deleted either way, and the UI surfaces a `false`.
    ///
    /// The delete is conditional on the key still being the one Forget
    /// started with. The transfer-offer alert is presented by UIKit above
    /// every sheet, so the user can accept an offer while the unregister
    /// below is in flight; deleting unconditionally would then destroy the
    /// key just imported, which has no backup.
    func forget() async -> Bool {
        let h = DistroManager.shared.handle
        forgetInProgress = true
        epoch &+= 1
        registerAgain = false
        // Let any in-flight register land at RFed before the unregister, so
        // RFed never sees register-after-unregister.
        if let inFlight = registerTask { await inFlight.value }

        var confirmed = false
        if client != nil, h != 0 {
            confirmed = await unregister(handle: h)
        }
        let result = await Task.detached(priority: .userInitiated) {
            DistroManager.shared.forget(expectedHandle: h)
        }.value

        epoch &+= 1
        registeredKey = nil
        status = .init()
        refresh()
        forgetInProgress = false
        // A key adopted meanwhile (result == .superseded) had its register
        // blocked by forgetInProgress; enrol it now. No-op without a key.
        registerIfNeeded()
        // The backup holds the same registrations: its own is removed there too (RfedBackup, §7.3).
        RfedBackup.shared.registrationsChanged()

        if !confirmed {
            print("[Distro] forget: RFed did not confirm unregister (stack running=\(client != nil))")
        }
        switch result {
        case .deleted: break
        case .deleteFailed:
            print("[Distro] forget: Keychain delete failed; the key may reload on next launch")
        case .superseded:
            print("[Distro] forget: a new distro was adopted meanwhile; kept it")
        }
        return confirmed
    }

    // MARK: - Identity transfer (send)

    /// Send the distro private key to another of our devices (SPEC §17.9;
    /// Android RfedDistroClient.sendIdentityTo, kt:216-248).
    ///
    /// The message is signed as this DEVICE, never the distro: the receiver
    /// must see which device offered it. Sent DIRECT; DistroTransferTracker
    /// falls back to a propagated copy on PROP_FALLBACK_REQUESTED or failure.
    /// True means submitted, not delivered — the outcome arrives via `notice`.
    func sendIdentity(toDeviceHashHex: String) async -> Bool {
        let hex = toDeviceHashHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hex.count == 32, let dest = Data(hexString: hex), dest.count == 16 else {
            print("[Distro] sendIdentity: not a 32-hex LXMF address")
            return false
        }
        guard let keyHex = DistroManager.shared.exportHex() else {
            print("[Distro] sendIdentity: no distro loaded")
            return false
        }
        guard let client else {
            print("[Distro] sendIdentity: stack not running")
            return false
        }
        guard hex != client.destHashHex, hex != distro?.deliveryHashHex else {
            print("[Distro] sendIdentity: refusing to send the identity to our own address")
            return false
        }
        let deviceHash = client.destHash
        let deviceHandle = client.identityHandle
        let direct = LxmfMethod.direct
        let bridge = RetichatBridge.shared

        return await Task.detached(priority: .userInitiated) { () -> Bool in
            // Android step 2: prime the path and link; the router requests the
            // recipient's key if it is unknown.
            _ = client.appLinkOpen(dest)

            let h = bridge.messageCreate(
                destHash: dest, sourceHash: deviceHash,
                content: "Distro identity transfer", title: "Distro Identity",
                method: direct, identityHandle: deviceHandle)
            guard h != 0 else { return false }

            guard DistroMessageFFI.addField(h, key: LxmfFieldKey.customType, value: DistroTransfer.customType),
                  DistroMessageFFI.addField(h, key: LxmfFieldKey.customData, value: keyHex) else {
                print("[Distro] sendIdentity: add field failed: \(DistroMessageFFI.lastError())")
                DistroMessageFFI.destroy(h)
                return false
            }
            guard DistroMessageFFI.sendViaAppLinks(h) else {
                print("[Distro] sendIdentity: send failed: \(DistroMessageFFI.lastError())")
                DistroMessageFFI.destroy(h)
                return false
            }
            if let hash = DistroMessageFFI.hash(h) {
                DistroTransferTracker.shared.track(hashHex: hash.hexString, handle: h)
            } else {
                // Submitted, but its outcome cannot be followed. Release our
                // registry handle — the router holds its own reference (as
                // sendPropagatedClone assumes), and nothing would ever
                // destroy it otherwise (GroupChatManager.track does the same).
                print("[Distro] sendIdentity: untracked transfer (no message hash)")
                DistroMessageFFI.destroy(h)
            }
            return true
        }.value
    }

    // MARK: - Notices

    /// Also used by ChatRepository for a transfer the NSE fetched but could
    /// not keep (PendingNotification.DistroTransferStash.lost).
    func post(notice: String) {
        self.notice = notice
    }

    func clearNotice() {
        notice = nil
    }

}

// MARK: - Message FFI (off the main actor)

/// Thin nonisolated wrappers over the lxmf_message_* C calls. LxmfClient's
/// static helpers are main-actor isolated under the project's default
/// isolation, and the transfer send and its fallback run on detached tasks.
nonisolated enum DistroMessageFFI {
    static func addField(_ h: UInt64, key: UInt8, value: String) -> Bool {
        value.withCString { lxmf_message_add_field(h, key, $0) == 0 }
    }

    static func sendViaAppLinks(_ h: UInt64) -> Bool {
        lxmf_message_send_via_app_links(h) == 0
    }

    static func hash(_ h: UInt64) -> Data? {
        var buf = [UInt8](repeating: 0, count: 32)
        let len = lxmf_message_hash(h, &buf, 32)
        guard len > 0 else { return nil }
        return Data(buf[0..<Int(len)])
    }

    static func clonePropagated(_ h: UInt64) -> UInt64 {
        lxmf_message_clone_propagated(h)
    }

    /// The message's state byte, or -1 for a handle the registry does not
    /// hold. Takes the message's lock: never on the main actor.
    static func state(_ h: UInt64) -> Int32 {
        lxmf_message_state(h)
    }

    /// The message's progress (0.0–1.0), or -1.0 for a handle the registry
    /// does not hold. Takes the message's lock: never on the main actor.
    static func progress(_ h: UInt64) -> Float {
        lxmf_message_progress(h)
    }

    static func destroy(_ h: UInt64) {
        _ = lxmf_message_destroy(h)
    }

    /// The retichat_*/rns_* error slot (thread-local in Rust): read on the
    /// thread whose call failed. Same as RetichatBridge.rnsLastError, callable
    /// without touching the main-actor `RetichatBridge.shared`.
    static func rnsLastError() -> String {
        guard let ptr = rns_last_error() else { return "unknown" }
        let s = String(cString: ptr)
        rns_free_string(ptr)
        return s.isEmpty ? "unknown" : s
    }

    /// The lxmf_* error slot. Read on the thread whose call failed.
    static func lastError() -> String {
        guard let ptr = lxmf_last_error() else { return "unknown" }
        let s = String(cString: ptr)
        lxmf_free_string(ptr)
        return s.isEmpty ? "unknown" : s
    }
}

// MARK: - Transfer outcome tracking

/// Follows an identity-transfer message to a user-visible outcome.
///
/// Mirrors GroupChatManager.swift:259-345 (and Android's DIRECT→PROPAGATED
/// order in sendIdentityTo): PROP_FALLBACK_REQUESTED (0x10) or a failure of
/// the DIRECT copy sends a propagated clone; the outcome is published as a
/// RfedDistroClient notice. The direct and propagated copies share one
/// message hash, so a second failure is the final one.
///
/// nonisolated + lock: tracked from a detached send task, consulted from
/// ChatRepository.handleMessageState on the main actor.
nonisolated final class DistroTransferTracker: @unchecked Sendable {

    static let shared = DistroTransferTracker()

    private struct Entry {
        let handle: UInt64
        var fallbackStarted: Bool
        var failures: Int
    }

    private let lock = NSLock()
    private var tracked: [String: Entry] = [:]
    private var _onTracked: (@Sendable (String) -> Void)?

    private init() {}

    /// Called after a hash is tracked, so ChatRepository can replay states
    /// that arrived before tracking (its earlyMessageStates buffer).
    var onTracked: (@Sendable (String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onTracked }
        set { lock.lock(); _onTracked = newValue; lock.unlock() }
    }

    func track(hashHex: String, handle: UInt64) {
        lock.lock()
        tracked[hashHex] = Entry(handle: handle, fallbackStarted: false, failures: 0)
        let cb = _onTracked
        lock.unlock()
        cb?(hashHex)
    }

    private enum Action {
        case none
        case fallback(UInt64)
        case finish(UInt64, notice: String?)
    }

    /// Returns false for hashes this tracker does not own. `client` is the
    /// running stack the caller holds; the tracker acts only while one exists
    /// (the FFI calls themselves are client-free).
    func handleMessageState(hashHex: String, state: UInt8, client: LxmfClient) -> Bool {
        let isFailure = state == 0xFD || state == 0xFE || state == 0xFF
        lock.lock()
        guard var e = tracked[hashHex] else {
            lock.unlock()
            return false
        }
        var action = Action.none
        switch state {
        case 0x10 where !e.fallbackStarted,
             _ where isFailure && !e.fallbackStarted:
            e.fallbackStarted = true
            if isFailure { e.failures += 1 }
            tracked[hashHex] = e
            action = .fallback(e.handle)
        case 0x04:
            // Direct SENT is terminal success; propagated SENT = held by the
            // node. The submission toast already said "Identity sent".
            tracked.removeValue(forKey: hashHex)
            action = .finish(e.handle, notice: nil)
        case 0x08:
            tracked.removeValue(forKey: hashHex)
            action = .finish(e.handle, notice: "Identity delivered")
        case _ where isFailure:
            e.failures += 1
            if e.failures >= 2 {
                tracked.removeValue(forKey: hashHex)
                action = .finish(e.handle, notice: "Could not deliver the identity")
            } else {
                tracked[hashHex] = e
            }
        default:
            break   // intermediate states, or a second 0x10
        }
        lock.unlock()

        switch action {
        case .none:
            break
        case .fallback(let handle):
            Task.detached(priority: .utility) { [weak self] in
                self?.sendPropagatedClone(hashHex: hashHex, directHandle: handle)
            }
        case .finish(let handle, let notice):
            DistroMessageFFI.destroy(handle)
            if let notice { Self.post(notice) }
        }
        return true
    }

    private func sendPropagatedClone(hashHex: String, directHandle: UInt64) {
        let clone = DistroMessageFFI.clonePropagated(directHandle)
        var sent = false
        if clone != 0 {
            sent = DistroMessageFFI.sendViaAppLinks(clone)
            if !sent { print("[Distro] transfer: propagated send failed: \(DistroMessageFFI.lastError())") }
            // The router retains the message; release the registry handle so it
            // cannot replace the direct handle under their shared hash.
            DistroMessageFFI.destroy(clone)
        } else {
            print("[Distro] transfer: propagated clone failed: \(DistroMessageFFI.lastError())")
        }
        if sent {
            print("[Distro] transfer: propagation fallback dispatched")
            Self.post("Not reachable directly — sending the identity via the propagation node")
            return
        }
        // The propagated copy counts as one failure; if the direct copy has
        // already failed too, this is final.
        lock.lock()
        var finalHandle: UInt64?
        if var e = tracked[hashHex] {
            e.failures += 1
            if e.failures >= 2 {
                tracked.removeValue(forKey: hashHex)
                finalHandle = e.handle
            } else {
                tracked[hashHex] = e
            }
        }
        lock.unlock()
        if let finalHandle {
            DistroMessageFFI.destroy(finalHandle)
            Self.post("Could not deliver the identity")
        }
    }

    /// Stack stop: release every tracked handle (ChatRepository.stopService
    /// does the same for its pendingOutbound).
    func clear() {
        lock.lock()
        let handles = tracked.values.map(\.handle)
        tracked.removeAll()
        lock.unlock()
        for h in handles { DistroMessageFFI.destroy(h) }
    }

    private static func post(_ notice: String) {
        Task { @MainActor in RfedDistroClient.shared.post(notice: notice) }
    }
}

// MARK: - Seen store

/// Remembers which distro messages have already been handed off.
///
/// Persisted, because the deferred queue outlives an app launch: a blob still
/// held by RFed would otherwise be re-admitted on next start and appear twice.
/// Keys are DistroCodec.seenKey (source:timestamp), oldest first, capped at 500
/// (Android UserPreferences.markDistroSeen).
nonisolated final class DistroSeenStore: @unchecked Sendable {
    private let defaultsKey = "distro_seen_keys"
    private let lock = NSLock()

    func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []).contains(key)
    }

    func record(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        let existing = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        let updated = DistroCodec.appendSeen(existing, key: key)
        if updated != existing { UserDefaults.standard.set(updated, forKey: defaultsKey) }
    }
}
