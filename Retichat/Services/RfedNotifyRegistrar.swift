//
//  RfedNotifyRegistrar.swift
//  Retichat
//
//  This device's wakes (RFed-spec-next RFed.md §6): the alias, its wake
//  address, and the relays registered with the home node.
//
//  The alias is an identity of its own, made once and kept in the keychain
//  the notification extension shares (PendingNotification.readAliasKey): the
//  node and a push bridge know the device only by it, never by its Device
//  Address (§6.1, §10). Its wake address is `rfed.notify` under it. A wake is
//  encrypted to the alias and names the node, the message and the channel
//  (§6.3); the app and the extension open it with the alias.
//
//  A relay is a row at the node: the wake address, and the push bridge it
//  goes through, or none (§6.2):
//
//    - through the bridge (`rfed.push`, PushBridgeConfig.plist
//      `PushBridgeAddress`), once the bridge holds this device's push token
//      in the new form (ApnsTokenRegistrar);
//    - with no bridge, while this device hosts its wake address itself: with
//      a mesh radio set up (§6.5; MeshWake.swift).
//
//  The node's hello lists the rows it holds, and RfedHello sends only the
//  differences (`relays`, `atHello`). The backup node holds the same relays
//  (§6.2, §7.3): its in-step run sends them there (RfedBackup), and a wake
//  that names it is acted on as one that names home.
//
//  Once, at the first start after the move, the old-version node this device
//  used is asked in today's form to forget the device's wake registrations
//  (§11.4; James, 2026-11-24: "Tell it once").
//

import Foundation

final class RfedNotifyRegistrar {
    static let shared = RfedNotifyRegistrar()

    private let bridge = RetichatBridge.shared
    private let prefs  = UserPreferences.shared

    /// The alias's identity handle in the stack (0: none loaded).
    @MainActor private(set) var aliasHandle: UInt64 = 0

    /// The wake address this run hosts (MeshWake), nil when it hosts none.
    @MainActor private var hostedWake: Data?

    /// Whether this run hosts its own wake address (RfedLink.holdsNoLink).
    @MainActor var hostsMeshRelay: Bool { hostedWake != nil }

    /// The bridge this run registered the push token at in the new form.
    @MainActor private var tokenAtBridge: Data?

    /// The relays registered at a node in this run, or being registered
    /// (node, bridge or "-"): the hello's differences and the token's
    /// arrival can each ask for the same one, and it goes once.
    @MainActor private var relaysSent = Set<String>()

    private init() {}

    // MARK: - The alias (§6.1)

    /// Load the alias, or make it once: kept in the keychain the extension
    /// shares. One that cannot be read now (the device not unlocked since it
    /// started) is not replaced: this run has no wakes, and the next start
    /// reads it.
    @MainActor
    func loadAlias() {
        guard aliasHandle == 0 else { return }
        var (key, status) = PendingNotification.readAliasKey()
        if key == nil, status == errSecItemNotFound, let made = RfedProtocol.newIdentityKey() {
            let stored = PendingNotification.storeAliasKey(made)
            if stored == errSecSuccess {
                key = made
                print("[RfedNotify] a new alias made and kept")
            } else {
                print("[RfedNotify] the new alias was not kept (\(stored)): no wakes this run")
            }
        }
        guard let key else {
            print("[RfedNotify] the alias could not be read (\(status)): no wakes this run")
            return
        }
        let handle = key.withUnsafeBytes { raw in
            retichat_identity_from_bytes(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(key.count))
        }
        guard handle != 0 else {
            print("[RfedNotify] the alias did not load: no wakes this run")
            return
        }
        aliasHandle = handle
        print("[RfedNotify] alias loaded, wake address \(wakeAddress?.hexString.prefix(8) ?? "?")")
    }

    /// The stack stopped: its wake address went with it, and the next start
    /// loads the alias again.
    @MainActor
    func stackStopped() {
        if aliasHandle != 0 { _ = retichat_identity_destroy(aliasHandle) }
        aliasHandle = 0
        hostedWake = nil
        tokenAtBridge = nil
        relaysSent.removeAll()
    }

    /// The wake address: `rfed.notify` under the alias.
    @MainActor var wakeAddress: Data? {
        aliasHandle == 0 ? nil : RfedProtocol.wakeAddress(alias: aliasHandle)
    }

    // MARK: - The relays, against the hello (§3.2, §6.2)

    /// This device's relays at its home node, as the hello's list 3 has them:
    /// `[wake address, bridge or null]`.
    @MainActor
    func relays() -> [[Any]] {
        guard let wake = wakeAddress?.hexString else { return [] }
        var rows: [[Any]] = []
        if let bridge = wantedBridge { rows.append([wake, bridge.hexString]) }
        if hostedWake != nil { rows.append([wake, NSNull()]) }
        return rows
    }

    /// The bridge this device's wakes go through: configured, with a push
    /// token, and the old-form removal done with (§11.4: proved, or sent at
    /// two starts with no proof). Wanted at the node from
    /// then on, also before this run's registration at the bridge is in:
    /// removing the row at each start until then would leave the device
    /// unwakeable meanwhile.
    @MainActor private var wantedBridge: Data? {
        guard let bridge = ApnsBridgeHashes.pushBridge, !prefs.apnsDeviceToken.isEmpty,
              prefs.rfedOldTokenRemovalDone else { return nil }
        return bridge
    }

    /// What the hello of the home node, or of the backup node (§7.3), says of
    /// the relays, brought in step: each row it has lost registered
    /// (`/notify/register` [alias key, bridge]), each it holds that this
    /// device no longer has removed (`/notify/unregister` [wake address,
    /// bridge]). False when one was not taken.
    @MainActor
    @discardableResult
    func atHello(node: String, register: [(String, String?)], unregister: [(String, String?)]) async -> Bool {
        var all = true
        for (wake, bridge) in unregister {
            let data = RfedProtocol.request(["path": "/notify/unregister", "wake_address": wake,
                                             "bridge": bridge ?? NSNull()])
            let ok = await send(node: node, path: "/notify/unregister", data)
            print("[RfedNotify] relay \(wake.prefix(8)) via \(bridge?.prefix(8) ?? "none"): \(ok ? "removed" : "not removed")")
            all = all && ok
        }
        for (wake, bridge) in register {
            _ = wake
            if !(await registerRelay(node: node, bridge: bridge.flatMap { Data(hexString: $0) })) { all = false }
        }
        return all
    }

    /// True when the node took it, or it was taken in this run already.
    @MainActor
    @discardableResult
    private func registerRelay(node: String, bridge: Data?) async -> Bool {
        // Keyed by the node the request goes to: the backup's in home's place while it is activated.
        let key = "\(RfedLink.serving(node))/\(bridge?.hexString ?? "-")"
        guard aliasHandle != 0, let aliasKey = self.bridge.identityPublicKey(handle: aliasHandle) else { return false }
        guard relaysSent.insert(key).inserted else { return true }
        let data = RfedProtocol.request(["path": "/notify/register", "alias_key": aliasKey.hexString,
                                         "bridge": bridge.map { $0.hexString } ?? NSNull()])
        let ok = await send(node: node, path: "/notify/register", data)
        if !ok { relaysSent.remove(key) }
        print("[RfedNotify] relay via \(bridge.map { String($0.hexString.prefix(8)) } ?? "none") at \(node.prefix(8)): \(ok ? "registered" : "not registered")")
        return ok
    }

    @MainActor
    private func send(node: String, path: String, _ data: Data?) async -> Bool {
        guard let data else { return false }
        let answer = await RfedLink.shared.request(nodeHex: node, path: path, payload: data)
        let verdict = RfedProtocol.accepted(path, answer)
        if !verdict.ok { print("[RfedNotify] \(path): \(verdict.reason ?? "no answer")") }
        return verdict.ok
    }

    /// The bridge holds the token in the new form now (ApnsTokenRegistrar):
    /// the relay through it goes to the home node at once when its last
    /// hello did not list it; otherwise the next hello brings it in step.
    @MainActor
    func tokenRegistered(at bridge: Data) {
        tokenAtBridge = bridge
        // The node that serves this device: the backup in home's place while it is activated.
        let node = RfedLink.serving(prefs.effectiveRfedNodeIdentityHash)
        guard let hello = RfedLink.shared.hellos[node], let wake = wakeAddress?.hexString else { return }
        let listed = (hello["relays"] as? [[Any]] ?? []).contains { row in
            row.count == 2 && (row[0] as? String) == wake && (row[1] as? String) == bridge.hexString
        }
        guard !listed else { return }
        Task {
            await registerRelay(node: node, bridge: bridge)
            // The backup holds the same relays (RfedBackup, RFed-spec-next RFed.md §7.3).
            RfedBackup.shared.registrationsChanged()
        }
    }

    // MARK: - The own wake address (§6.5, MeshWake.swift)

    /// Host the wake address with a mesh radio set up, or on a low data rate
    /// connection (RfedLink.judgeConnection): proving every packet
    /// that reaches it, each wake opened with the alias and posted as
    /// `MeshWake.received`. Announced through the radios when it has not been
    /// in the last day. Its relay with no bridge then goes to the node by the
    /// hello's differences, or at once when the hello is in.
    @MainActor
    func hostWake() {
        guard hostedWake == nil, aliasHandle != 0 else { return }
        // The nodes a wake may name (§6.3): home and the backup (§7.3). A
        // backup chosen later in this run is told apart in the app
        // (RfedBackup.isBackup(link:)).
        let home = [UserPreferences.shared.effectiveRfedNodeIdentityHash, UserPreferences.shared.effectiveRfedBackupNodeIdentityHash]
            .filter { !$0.isEmpty }.compactMap { RfedLink.destHash(nodeHex: $0) }
        guard RfedProtocol.hostWake(alias: aliasHandle, home: home, { json in
            NotificationCenter.default.post(name: MeshWake.received, object: nil, userInfo: [MeshWake.payloadKey: json])
        }) else {
            print("[MeshWake] the wake address was not hosted: \(bridge.rnsLastError() ?? "unknown error")")
            return
        }
        hostedWake = wakeAddress
        let last = prefs.meshWakeAnnouncedAt
        if Date().timeIntervalSince1970 - last >= 24 * 3600 {
            let went = RfedProtocol.announceWake(alias: aliasHandle, interfaces: nil)
            if went > 0 { prefs.meshWakeAnnouncedAt = Date().timeIntervalSince1970 }
            print("[MeshWake] wake address announced on \(went) interface(s)")
        }
        print("[MeshWake] wake address \(hostedWake?.hexString.prefix(8) ?? "?") hosted")
        let node = RfedLink.serving(prefs.effectiveRfedNodeIdentityHash)
        if let hello = RfedLink.shared.hellos[node], let wake = hostedWake?.hexString {
            let listed = (hello["relays"] as? [[Any]] ?? []).contains { row in
                row.count == 2 && (row[0] as? String) == wake && row[1] is NSNull
            }
            if !listed { Task { await registerRelay(node: node, bridge: nil) } }
        }
        // The backup holds the same relays (RfedBackup, §7.3).
        RfedBackup.shared.registrationsChanged()
    }

    // MARK: - Leaving a node

    /// A node given up (another home or backup chosen, backup switched off,
    /// `no_backup`) is told to forget this device (`/forget`, §3.6), after its
    /// hello and the pull of what waits there, or in place of a refused hello
    /// (RfedBackup, §7.3). True when it answered [true].
    @MainActor
    func deregisterFrom(oldRfedIdentityHashHex: String) async -> Bool {
        let node = RfedLink.normal(oldRfedIdentityHashHex)
        guard RfedLink.destHash(nodeHex: node) != nil, let data = RfedProtocol.request(["path": "/forget"]) else { return false }
        let ok = await send(node: node, path: "/forget", data)
        print("[RfedNotify] /forget at the node given up \(node.prefix(8)): \(ok ? "forgotten" : "not answered true")")
        // What it held is gone: a relay registered there in this run goes again if it is wanted there again.
        relaysSent = relaysSent.filter { !$0.hasPrefix(node + "/") }
        return ok
    }

    // MARK: - The old node, told once (§11.4)

    /// At the first start after the move to this standard, the old-version
    /// node this device used, the one chosen in Settings or else today's
    /// default, is asked once to forget its wake registrations, with today's
    /// request kept for just that: `/rfed/notify/clear` on its `rfed.notify`,
    /// signed as today's requests are. Once, whatever comes of it: an answer
    /// that does not come is written in the log.
    @MainActor
    func tellOldNodeOnce(identityHandle: UInt64) {
        guard !prefs.rfedOldNodeTold else { return }
        prefs.rfedOldNodeTold = true
        let chosen = UserPreferences.normalizedHex(prefs.rfedNodeIdentityHash)
        let old = chosen.isEmpty ? UserPreferences.todaysDefaultRfedNodeIdentityHash : chosen
        let destHex = RfedChannelClient.rfedDestHash(identityHashHex: old, app: "rfed", aspects: ["notify"])
        guard destHex.count == 32, let dest = Data(hexString: destHex),
              let payload = todaysSignedClear(identityHandle: identityHandle) else {
            print("[RfedNotify] the old node \(old.prefix(8)) could not be told")
            return
        }
        print("[RfedNotify] telling the old node \(old.prefix(8)) once to forget this device's wakes")
        Task { @MainActor in
            let csm = ConnectionStateManager.shared
            let answer = await csm.appLinkSend(destHash: dest, app: "rfed", aspects: ["notify"],
                                               path: "/rfed/notify/clear", payload: payload)
            csm.closeAppLink(destHash: dest)
            print("[RfedNotify] the old node \(old.prefix(8)) \(answer == Data([0xc3]) ? "forgot this device's wakes" : "did not answer true; not asked again")")
        }
    }

    /// Today's signed clear: `[bin value, bin public key, bin signature]`, the
    /// value the msgpack `["clear", nil, nil]` and the signature over it.
    @MainActor
    private func todaysSignedClear(identityHandle: UInt64) -> Data? {
        let value = Data([0x93, 0xa5]) + Data("clear".utf8) + Data([0xc0, 0xc0])
        guard let pubkey = bridge.identityPublicKey(handle: identityHandle),
              let sig = bridge.identitySign(handle: identityHandle, data: value) else { return nil }
        func bin(_ d: Data) -> Data { Data([0xc4, UInt8(d.count)]) + d }
        return Data([0x93]) + bin(value) + bin(pubkey) + bin(sig)
    }
}
