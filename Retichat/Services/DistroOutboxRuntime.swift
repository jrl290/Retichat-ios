//
//  DistroOutboxRuntime.swift
//  Retichat
//
//  What this device owes its distro, on iOS: the DistroOutbox wired to
//  SwiftData (SwiftDataOutboxStore), to the propagation link and uploads in the
//  glue crate (RetichatBridge.propagationUpload and its link events), to the
//  stack's start and stop, and to the distro the device holds (DistroManager).
//  RFed SPEC §17.12 "On the sending device", §17.11, "The phones' outbox".
//  Mirrors Retichat-android service/DistroOutboxRuntime.kt.
//
//  The outbox decides on its own executor (an actor, as Android decides on its
//  distro-outbox thread), so each event, a proof, a loss or a link coming up,
//  runs to completion before the next: the stack's threads only hand them over.
//  Building an upload (its stamp) runs off every actor, on a detached task.
//
//  It never starts the propagation link: the link is the one the router holds
//  for the propagation node (ChatRepository.startPropagationPolling and the poll
//  set the node on the router, which opens it), and what is owed waits for that
//  link to come up. The node is the RFed node's own lxmf.propagation, or the
//  Settings override (UserPreferences.effectiveLxmfPropagationHash): the one a
//  distro's messages are fanned out from.
//
//  The link comes up in two ways (James, 2026-10-03), and both are events the
//  stack tells, never read by polling (DESIGN_PRINCIPLES §1 and §3): a new link's
//  establishment (AppLinks' ACTIVE, DistroOutbox.onLinkEstablished), and a STALE
//  link's recovery because the node is heard on it again (AppLinks' RECOVERED,
//  DistroOutbox.onLinkRecovered). The reference's `Link.__receive` makes a STALE
//  link ACTIVE again and tells no one; Reticulum-rust's `link_recovered` callback
//  (an API extension, PARITY-AUDIT-1.5.2.md A34) tells AppLinks, which reports
//  RECOVERED with the link's id, for the link it still holds. Until that was
//  wired (2026-10-06) what was owed when a STALE link recovered waited for the
//  next establishment (about 35 s on staging). A held STALE link that is replaced
//  by a new one, or that times out and is re-opened, is an establishment as
//  before; the outbox itself runs a recovery only while that link is still the
//  propagation link (DistroOutbox.onLinkRecovered). The same as Android's.
//
//  An upload that never left the device, because no interface could carry its
//  packet (the glue's send could not queue it), is no failure: it goes when an
//  interface comes back online as well as at the next coming-up (James, 2026-10-06).
//  That third event is the stack's own interface up-edge (Transport's
//  `set_interface_online`, told by `retichat_interface_up_register`), never the
//  OS's "the network is available" (DistroOutbox.onInterfaceUp).
//

import Combine
import Foundation
import SwiftData

// MARK: - Log

/// Where the outbox says what it says. An error is also kept for a screen that shows it.
nonisolated final class DistroOutboxLog: OutboxLog, @unchecked Sendable {
    func info(_ message: String) { print("[DistroOutbox] \(message)") }
    func warn(_ message: String) { print("[DistroOutbox] WARN \(message)") }
    func error(_ message: String) {
        print("[DistroOutbox] ERROR \(message)")
        Task { @MainActor in DistroOutboxRuntime.shared.lastError = message }
    }
}

// MARK: - The propagation link and the uploads on it

nonisolated struct DistroOutboxFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// `PropagationPort` over the glue crate: the link AppLinks holds for the
/// propagation node, and uploads on it. While the router's propagation goes
/// on the RFed node's rfed.link (RfedPropagationCarrier; RFed-spec-next
/// RFed.md §5.5, §8) that link is the node's rfed.link: a sealed entry goes as
/// a `/distro/sync` request, its answer `[true]` is the proof, and a loss
/// never tears the link down, since it carries every other RFed request.
nonisolated final class FFIPropagationPort: PropagationPort, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Data?
    private var rfedDerived: Data?
    /// The RFed node's rfed.link the uploads go on, while it carries the propagation.
    private var rfedLink: (dest: Data, node: String)?
    private let bridge: RetichatBridge

    init(bridge: RetichatBridge) {
        self.bridge = bridge
    }

    /// The propagation node this device uploads to, or nil when none is known, and the
    /// configured RFed's own lxmf.propagation hash, derived from its identity whatever the
    /// Settings override says (`UserPreferences.rfedDerivedLxmfPropagationHash`), or nil when
    /// no RFed is configured. The distro sync proof goes only when the two are the same node
    /// (DISTRO-SYNC-PROOF-DESIGN.md §5.4).
    func setNode(_ node: Data?, rfedDerived: Data?) {
        lock.lock(); defer { lock.unlock() }
        current = node
        self.rfedDerived = rfedDerived
    }

    func node() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// The RFed node (hex) whose rfed.link carries the uploads, or nil: on the
    /// link to lxmf.propagation (`DistroOutboxRuntime.refreshNode`).
    func setRfedLink(dest: Data?, node: String?) {
        lock.lock(); defer { lock.unlock() }
        if let dest, let node { rfedLink = (dest, node) } else { rfedLink = nil }
    }

    private func carrier() -> (dest: Data, node: String)? {
        lock.lock(); defer { lock.unlock() }
        return rfedLink
    }

    /// The destination whose link the uploads go on, and whose link events the outbox follows.
    func linkDest() -> Data? { carrier()?.dest ?? node() }

    private func nodeAndRfed() -> (node: Data?, rfedDerived: Data?) {
        lock.lock(); defer { lock.unlock() }
        return (current, rfedDerived)
    }

    func held() -> HeldLink? {
        guard let dest = linkDest(), let link = bridge.propagationLink(node: dest) else { return nil }
        return HeldLink(id: link.id, active: link.active)
    }

    /// The upload of `entry` for the node it goes to now. A sealed entry is built from its
    /// own sealed bytes, with its distro sync proof only for the configured RFed's own
    /// lxmf.propagation (three elements); any other node, a Settings override among them,
    /// gets LXMF's two, since LXMF drops an envelope of any other length (RFed SPEC §17.13,
    /// DISTRO-SYNC-PROOF-DESIGN.md §5.4). Both kinds carry it (James, 2026-10-10, Q1),
    /// so a sent copy owed to a distro the device has since given up still goes with its
    /// claim. An entry owed without a seal is built the legacy way.
    nonisolated(nonsending) func build(_ entry: OwedEntry) async throws -> Data {
        let (node, rfedDerived) = nodeAndRfed()
        guard let node else { throw DistroOutboxFailure(message: "no propagation node is configured") }
        guard let key = Data(hexString: entry.distroKey), key.count == 64 else {
            throw DistroOutboxFailure(message: "the distro's key is not 64 bytes of hex")
        }
        let how = UploadBuild.of(entry, node: node, rfedDerived: rfedDerived)
        // On the RFed node's link a sealed entry is a Distro Sync message
        // (RFed-spec-next RFed.md §5.5): the mark, the message as LXMF would
        // upload it (its Distro Address, then its encrypted part: the sealed
        // bytes), and LXMF's stamp over both, at what the node's
        // lxmf.propagation announce asks less its flexibility (§8). The
        // node hands it to the Distro's other devices and wakes none of them.
        if let rfed = carrier(), how != .legacy, let sealed = entry.sealed {
            guard let asks = RfedProtocol.node(identityHex: rfed.node)?.lxmfAsks else {
                throw DistroOutboxFailure(message: "LXMF's terms at the RFed node are not heard yet")
            }
            return try await Task.detached(priority: .utility) { () throws -> Data in
                guard let data = RfedProtocol.distroSync(message: sealed, cost: UInt32(max(0, asks))) else {
                    throw DistroOutboxFailure(message: "the Distro Sync message was not made: \(DistroMessageFFI.rnsLastError())")
                }
                return data
            }.value
        }
        let packed = entry.packed
        let sealed = entry.sealed
        let syncSig = entry.syncSig
        let stamp = entry.stamp
        let direct = entry.kind == .direct
        let bridge = bridge
        // Mining the stamp blocks: it runs on its own thread, never the caller's.
        return try await Task.detached(priority: .utility) { () throws -> Data in
            let upload: Data?
            switch how {
            case .sealed(let withClaim) where direct:
                // A message received direct (RFed SPEC §17.15) goes as it came: the sender's sealed
                // message and stamp, which a new one replaces only when the node's cost has risen above it.
                guard let sealed, let syncSig, let stamp else {
                    throw DistroOutboxFailure(message: "a message received direct is kept with its sealed bytes, sync signature and the sender's stamp")
                }
                upload = bridge.propagationBuildDirectUpload(distroPublicKey: key, sealed: sealed, stamp: stamp, syncSig: syncSig,
                                                             withClaim: withClaim, node: node)
            case .sealed(let withClaim):
                guard let sealed, let syncSig else { throw DistroOutboxFailure(message: "the sealed entry lost its seal") }
                upload = bridge.propagationBuildSealedUpload(distroPublicKey: key, sealed: sealed, syncSig: syncSig,
                                                             withClaim: withClaim, node: node)
            case .legacy:
                upload = bridge.propagationBuildUpload(distroPublicKey: key, packed: packed, node: node)
            }
            guard let upload else { throw DistroOutboxFailure(message: DistroMessageFFI.rnsLastError()) }
            return upload
        }.value
    }

    /// Transport's interface up-edge count, taken just before an upload is handed over
    /// (app-links `UpEdgeMark`).
    func upEdgeMark() -> UInt64 { bridge.interfaceUpMark() }

    /// Whether an interface came up after `mark` was taken.
    func cameUpSince(_ mark: UInt64) -> Bool { bridge.interfaceCameUpSince(mark) }

    func upload(_ upload: Data, sink: UploadSink) throws -> UploadLeft? {
        if let rfed = carrier() { return uploadOnRfedLink(rfed, upload: upload, sink: sink) }
        guard let node = node() else { return nil }
        let watched = WatchedSink(sink)
        guard let started = bridge.propagationUpload(node: node, upload: upload, sink: watched) else {
            print("[DistroOutbox] upload did not leave: \(DistroMessageFFI.rnsLastError())")
            return nil
        }
        if !started.resource {
            // DESIGN_PRINCIPLES §1: the node proves a packet it holds at once. At 5 s with no
            // proof the violation is logged; it decides nothing (the proof, or the packet's
            // loss, does). A Resource's own progress is watched in the stack.
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(DistroOutbox.proofLiveMs + 1) * 1_000_000)
                if !watched.decided {
                    // NEVER REMOVE EVER — see DESIGN_PRINCIPLES.md §1
                    print("[DistroOutbox] §1 VIOLATION: the propagation node has not proved an upload within "
                          + "\(DistroOutbox.proofLiveMs / 1000) s; its proof, or the packet's loss, decides it")
                }
            }
        }
        return UploadLeft(linkId: started.linkId, resource: started.resource)
    }

    /// `upload` as a request on the RFed node's rfed.link, which must be
    /// ACTIVE (RFed-spec-next RFed.md §3.3): a Distro Sync message as
    /// `/distro/sync` (§5.5), anything else as LXMF's upload,
    /// `/propagation/upload` (§8). The node answers once it has checked and
    /// stored it: `[true]` is the proof; a refusal or no answer is a loss, and
    /// the link is kept. Over the link MDU the request goes as a Resource, as
    /// RNS carries any request.
    private func uploadOnRfedLink(_ rfed: (dest: Data, node: String), upload: Data, sink: UploadSink) -> UploadLeft? {
        guard let link = bridge.propagationLink(node: rfed.dest), link.active else {
            print("[DistroOutbox] upload did not leave: rfed.link is not up")
            return nil
        }
        let sync = Self.isDistroSync(upload)
        let path = sync ? "/distro/sync" : "/propagation/upload"
        let payload = sync ? upload : RfedChannelClient.msgpackBin(upload)
        Task { @MainActor in
            let answer = await RfedLink.shared.request(nodeHex: rfed.node, path: path, payload: payload)
            let verdict = RfedProtocol.accepted(path, answer)
            if verdict.ok {
                sink.proved()
            } else {
                print("[DistroOutbox] \(path) on rfed.link not proved: \(verdict.reason ?? "no answer")")
                sink.lost()
            }
        }
        return UploadLeft(linkId: link.id, resource: payload.count > Self.rfedLinkMdu)
    }

    /// Whether `data`, the data of a request, is a Distro Sync message: a
    /// bin that starts with the 16 bytes `rfed.distro.sync` (§5.5).
    static func isDistroSync(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(5))
        let header: Int
        switch bytes.first {
        case 0xc4: header = 2
        case 0xc5: header = 3
        case 0xc6: header = 5
        default: return false
        }
        return data.count >= header + 16 && Data(data.dropFirst(header).prefix(16)) == Data("rfed.distro.sync".utf8)
    }

    /// RNS's link MDU: a request larger than this goes as a Resource.
    private static let rfedLinkMdu = 431
}

/// An upload's sink that notes it was decided, for the §1 watch.
nonisolated private final class WatchedSink: UploadSink, @unchecked Sendable {
    private let inner: UploadSink
    private let lock = NSLock()
    private var flag = false

    init(_ inner: UploadSink) { self.inner = inner }

    var decided: Bool { lock.lock(); defer { lock.unlock() }; return flag }

    private func mark() { lock.lock(); flag = true; lock.unlock() }

    func proved() { mark(); inner.proved() }
    func lost() { mark(); inner.lost() }
    /// A Resource whose first advertisement no interface carried: decided, never sent.
    func neverLeft() { mark(); inner.neverLeft() }
}

/// Where the stack's threads hand a link's coming-up: the one outbox and the node it watches.
nonisolated private enum PropagationLinkTarget {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var target: (node: String, outbox: DistroOutbox)?

    static func set(node: Data?, outbox: DistroOutbox?) {
        lock.lock(); defer { lock.unlock() }
        if let node, let outbox { target = (node.hexString, outbox) } else { target = nil }
    }

    /// A new propagation link's establishment is its ACTIVE event, carrying the link;
    /// a STALE one's recovery (the node was heard on it again) is its RECOVERED event,
    /// carrying the link too. Each is its own coming-up, on the outbox's own executor.
    static func deliver(dest: Data, status: UInt8, linkId: Data?) {
        lock.lock()
        let current = target
        lock.unlock()
        guard let current, dest.hexString == current.node, let linkId, !linkId.isEmpty else { return }
        let id = linkId.hexString
        if status == RetichatBridge.appLinkActive {
            print("[DistroOutbox] propagation link established \(id.prefix(8))")
            current.outbox.spawn { await current.outbox.onLinkEstablished(id) }
        } else if status == RetichatBridge.appLinkRecovered {
            print("[DistroOutbox] propagation link recovered \(id.prefix(8))")
            current.outbox.spawn { await current.outbox.onLinkRecovered(id) }
        }
    }

    /// RFed brought the message `msgHash` (a pull or a live delivery): a message received
    /// direct with that hash is owed no more (RFed SPEC §17.15, DistroOutbox.onBrought).
    static func brought(_ msgHash: String) {
        lock.lock()
        let current = target
        lock.unlock()
        guard let current else { return }
        current.outbox.spawn { await current.outbox.onBrought(msgHash) }
    }

    /// A pull of the distro finished with every round answered: what was received direct and
    /// not brought goes now (RFed SPEC §17.15, DistroOutbox.onPulled). A pull's `brought` events
    /// are spawned before this one; should the actor run them out of order, the one cost is an
    /// upload RFed already holds, which it takes and does nothing with.
    static func pulled() {
        lock.lock()
        let current = target
        lock.unlock()
        guard let current else { return }
        current.outbox.spawn { await current.outbox.onPulled() }
    }

    /// A Reticulum interface came online: what never left the device goes now, if the
    /// propagation link is up (DistroOutbox.onInterfaceUp), on the outbox's own executor.
    static func deliverInterfaceUp(name: String) {
        lock.lock()
        let current = target
        lock.unlock()
        guard let current else { return }
        print("[DistroOutbox] interface \(name) online")
        current.outbox.spawn { await current.outbox.onInterfaceUp(name) }
    }
}

// MARK: - The runtime

@MainActor
final class DistroOutboxRuntime: ObservableObject {
    static let shared = DistroOutboxRuntime()

    /// The last thing the outbox said as an error (an upload not proved, a write
    /// refused), for a screen that shows it.
    @Published fileprivate(set) var lastError: String?

    private var container: ModelContainer?
    private var outbox: DistroOutbox?
    private let bridge = RetichatBridge.shared
    private let port: FFIPropagationPort
    private weak var client: LxmfClient?
    private var distroWatch: AnyCancellable?
    /// Waiting for the Keychain to say what distro this device holds (`start`).
    private var settledWatch: AnyCancellable?
    private var linkEventsRegistered = false
    private var interfaceUpRegistered = false
    /// Begun (the device knows its distro) and not stopped: the link it follows may change.
    private var running = false

    /// Bumped by start and stop: a start that finds it changed has been stopped.
    private var generation = 0
    /// Start and stop run in the order they were asked, never over one another.
    private var lifecycle: Task<Void, Never>?

    private init() {
        port = FFIPropagationPort(bridge: bridge)
    }

    /// The store's container, from the app (RetichatAppDelegate), before the stack starts.
    func configure(container: ModelContainer) {
        self.container = container
    }

    /// The outbox, made on first use. It loads what a previous run left owed in `start`.
    private func ensureOutbox() -> DistroOutbox? {
        if let outbox { return outbox }
        guard let container else { return nil }
        let created = DistroOutbox(
            store: SwiftDataOutboxStore(container: container),
            port: port,
            heldDistro: { DistroManager.shared.info().map { HeldDistro(delivery: $0.deliveryHashHex, publicKey: $0.publicKeyHex) } },
            distroKnown: { DistroManager.shared.isSettled },
            log: DistroOutboxLog())
        outbox = created
        // Every change of the distro held (forgotten, generated, imported), and once at load:
        // the membership messages owed to a distro no longer held are dropped (James, 2026-10-03).
        distroWatch = RfedDistroClient.shared.$distro.sink { _ in
            created.spawn { await created.onDistroChanged() }
        }
        return created
    }

    private func chain(_ work: @escaping @Sendable () async -> Void) {
        let previous = lifecycle
        lifecycle = Task {
            await previous?.value
            await work()
        }
    }

    /// The propagation node: the Settings override, else the RFed node's own
    /// lxmf.propagation (UserPreferences.effectiveLxmfPropagationHash); and the RFed node's own
    /// lxmf.propagation whatever the override says (UserPreferences.rfedDerivedLxmfPropagationHash),
    /// the one node the distro sync proof goes to (DISTRO-SYNC-PROOF-DESIGN.md §5.4).
    private func refreshNode() {
        func hash16(_ hex: String) -> Data? {
            Data(hexString: hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.count == 16 ? $0 : nil }
        }
        let node = hash16(UserPreferences.shared.effectiveLxmfPropagationHash)
        port.setNode(node, rfedDerived: hash16(UserPreferences.shared.rfedDerivedLxmfPropagationHash))
        // While the router's propagation goes on the RFed node's rfed.link, so do the uploads
        // (RfedPropagationCarrier): the backup's while it is activated (RFed-spec-next RFed.md §7.3).
        let rfedNode = UserPreferences.shared.rfedNodeInUse.lowercased()
        if let node, RfedPropagationCarrier.shared.carries(node), let dest = RfedLink.destHash(nodeHex: rfedNode) {
            port.setRfedLink(dest: dest, node: rfedNode)
        } else {
            port.setRfedLink(dest: nil, node: nil)
        }
    }

    /// The propagation's link changed (RfedPropagationCarrier: to the RFed node's
    /// rfed.link, or back): the events followed are that link's, and a link already
    /// up is its coming-up, as at `start`.
    static func linkChanged() {
        shared.followLink()
    }

    private func followLink() {
        refreshNode()
        guard let outbox, running else { return }
        PropagationLinkTarget.set(node: port.linkDest(), outbox: outbox)
        if let held = port.held(), held.active {
            outbox.spawn { await outbox.onLinkEstablished(held.id) }
        }
    }

    /// The stack is up (called from its start, once the router has its propagation node): load
    /// what a previous run left owed and listen for the propagation link. The link's
    /// coming-up (a new link's establishment) is what uploads it. A propagation link that is
    /// already ACTIVE when this runs came up before it listened, and is that link's
    /// coming-up all the same.
    ///
    /// It starts once the device knows what distro it holds (DistroManager.isSettled): on a
    /// background launch before the first unlock the Keychain cannot be read, and "no distro" is
    /// no finding, so nothing is loaded, dropped or uploaded until it is (an event, never a
    /// timer: RfedDistroClient publishes `distroSettled`). A link already ACTIVE then is
    /// the first the outbox hears of, and its coming-up all the same.
    func start(client: LxmfClient) {
        self.client = client
        generation += 1
        let mine = generation
        settledWatch = nil
        guard DistroManager.shared.isSettled else {
            print("[DistroOutbox] waiting for the Keychain: the distro this device holds is not known yet")
            settledWatch = RfedDistroClient.shared.$distroSettled.sink { [weak self] settled in
                // Published before the property changes: read it on the next turn of the main actor.
                guard settled else { return }
                Task { @MainActor in
                    guard let self, mine == self.generation, self.settledWatch != nil else { return }
                    self.settledWatch = nil
                    self.begin(mine)
                }
            }
            return
        }
        begin(mine)
    }

    private func begin(_ mine: Int) {
        refreshNode()
        guard let outbox = ensureOutbox() else {
            print("[DistroOutbox] no store is configured: nothing is kept for the distro")
            return
        }
        running = true
        PropagationLinkTarget.set(node: port.linkDest(), outbox: outbox)
        chain { [weak self] in
            await outbox.start()
            await self?.listen(outbox, generation: mine)
        }
    }

    /// Register for the link's events and take the link already up as a coming-up.
    private func listen(_ outbox: DistroOutbox, generation mine: Int) {
        guard mine == generation else { return }
        if !linkEventsRegistered {
            if bridge.propagationLinkEventsRegister(handler: { dest, status, linkId in
                PropagationLinkTarget.deliver(dest: dest, status: status, linkId: linkId)
            }) {
                linkEventsRegistered = true
            } else {
                print("[DistroOutbox] link events not registered: \(DistroMessageFFI.rnsLastError())")
            }
        }
        // An interface that comes back online sends what never left the device (James, 2026-10-06).
        if !interfaceUpRegistered {
            if bridge.interfaceUpRegister(handler: { name in PropagationLinkTarget.deliverInterfaceUp(name: name) }) {
                interfaceUpRegistered = true
            } else {
                print("[DistroOutbox] interface up-edges not registered: \(DistroMessageFFI.rnsLastError())")
            }
        }
        // Not awaited: a flush builds stamps, and the lifecycle must not wait for it.
        let port = port
        if let held = port.held(), held.active {
            outbox.spawn { await outbox.onLinkEstablished(held.id) }
        }
    }

    /// The stack is stopping: no proof can come for an upload still open, so each is
    /// decided not proved, and nothing is sent. The stack's shutdown drops the link
    /// callbacks and `interfaceUpClear` the interface one; the next `start` registers them again.
    func stop() {
        generation += 1
        running = false
        settledWatch = nil
        linkEventsRegistered = false
        bridge.propagationLinkEventsClear()
        interfaceUpRegistered = false
        bridge.interfaceUpClear()
        PropagationLinkTarget.set(node: nil, outbox: nil)
        guard let outbox else { return }
        chain { await outbox.onStop() }
    }

    // MARK: What the user's actions owe

    /// The user joined or left `channelName` on this device (`op` "join" or "leave", at `atMs`
    /// from `DistroChannelSync.stampLocal`): with a distro, owe it the membership message C
    /// (RFed SPEC §17.12 "Who sends it"). The message is packed and signed by the distro
    /// once, here, and kept until the node proves it. A later action on the channel
    /// replaces it. Nothing here waits for the network: the upload is made on its own task.
    /// Never throws.
    func oweChannelSync(op: String, channelName: String, channelHashHex: String, atMs: Int64) async {
        guard let (distro, signer) = DistroManager.shared.signing() else { return }
        guard let outbox = ensureOutbox() else { return }
        refreshNode()
        guard let deviceHex = client?.destHashHex, DistroCodec.isAddressHex(deviceHex) else {
            print("[DistroOutbox] the \(op) of #\(channelName) not sent to the distro: this device's address is not known (§17.12)")
            return
        }
        let bridge = bridge
        let label = "the \(op) of #\(channelName) (§17.12)"
        guard let (packed, hash, sealed) = await Self.pack(bridge: bridge, distro: distro, signer: signer, title: "", content: "",
                                                           method: LxmfMethod.direct, label: label, fields: { handle in
            bridge.messageSetDistroChannelSync(handle: handle, op: op, name: channelName, atMs: atMs, deviceHex: deviceHex)
        }) else {
            fail("The \(op) of #\(channelName) was not sent to the distro: it could not be made")
            return
        }
        await outbox.owe(OwedEntry(
            id: DistroChannelSync.entryId(channelHashHex), kind: .channel,
            distro: distro.deliveryHashHex, distroKey: distro.publicKeyHex,
            msgHash: hash, packed: packed, label: label,
            op: op, name: channelName, atMs: atMs,
            sealed: sealed?.sealed, syncSig: sealed?.syncSig))
    }

    /// The §17.11 sent copy of a message this device just sent as the distro to
    /// `recipient`: the same text, from D to D, with the recipient (0xFC) and this
    /// device's address (0xFD), packed and signed once and owed until the node proves
    /// it. REACTIONS-DESIGN.md §5.2: also M's own LXMF hash `sentHash` (64 hex) as
    /// SENT_HASH (0xD1 key 12), and M's 0x40 unchanged when M is a reaction. Never throws.
    func oweSentCopy(recipient: Data, title: String, content: String, sentHash: String,
                     reaction: (to: Data, content: String)? = nil) async {
        guard let (distro, signer) = DistroManager.shared.signing() else { return }
        guard let outbox = ensureOutbox() else { return }
        refreshNode()
        let recipientHex = recipient.hexString
        guard let deviceHex = client?.destHashHex, DistroCodec.isAddressHex(deviceHex) else {
            print("[DistroOutbox] sent copy: this device's address is not known — no copy for \(recipientHex.prefix(8))")
            return
        }
        let bridge = bridge
        let label = "the sent-copy for \(recipientHex.prefix(8)) (§17.11)"
        guard let (packed, hash, sealed) = await Self.pack(bridge: bridge, distro: distro, signer: signer, title: title, content: content,
                                                           method: LxmfMethod.direct, label: label, fields: { handle in
            DistroMessageFFI.addField(handle, key: LxmfFieldKey.customType, value: DistroSent.customType)
                && DistroMessageFFI.addField(handle, key: LxmfFieldKey.customData, value: recipientHex)
                && DistroMessageFFI.addField(handle, key: LxmfFieldKey.customMeta, value: deviceHex)
                && LxmfClient.messageSetSentHash(handle, sentHash)
                && (reaction.map { LxmfClient.messageSetReaction(handle, to: $0.to, content: $0.content) } ?? true)
        }) else {
            fail("A sent message was not copied to the distro: the copy could not be made")
            return
        }
        await outbox.owe(OwedEntry(
            id: "sent:\(hash)", kind: .sent,
            distro: distro.deliveryHashHex, distroKey: distro.publicKeyHex,
            msgHash: hash, packed: packed, label: label,
            toHex: recipientHex,
            sealed: sealed?.sealed, syncSig: sealed?.syncSig))
    }

    /// GROUPS-DISTRO-DESIGN.md §10.5-§10.6: the group sync G of an action the user made as D in
    /// a D-group whose own address is `groupD`: from D to D, signed by D, its fields set by the
    /// writer from `syncJson` (the unwrap's `group_sync` object without `by` and `problem`) with
    /// this device's address in 0xFD, packed and sealed once, here, and owed on its own under
    /// `group:<hash>` until the node proves it. Kept when the device gives D up. Nothing when this
    /// device does not hold `groupD` now: the caller's groupSigner refused then already (§8.7).
    /// Never throws.
    func oweGroupSync(groupD: String, syncJson: String, deviceHex: String, label: String) async {
        guard let (distro, signer) = DistroManager.shared.signing(), distro.deliveryHashHex == groupD else {
            print("[DistroOutbox] \(label) not owed: this device does not hold the distro \(groupD.prefix(8)) (GROUPS-DISTRO-DESIGN.md §8.7)")
            return
        }
        guard let outbox = ensureOutbox() else { return }
        refreshNode()
        let device = DistroCodec.isAddressHex(deviceHex) ? deviceHex : (client?.destHashHex ?? "")
        guard DistroCodec.isAddressHex(device) else {
            print("[DistroOutbox] \(label) not owed: this device's address is not known (§17.14)")
            return
        }
        let bridge = bridge
        guard let (packed, hash, sealed) = await Self.pack(bridge: bridge, distro: distro, signer: signer, title: "", content: "",
                                                           method: LxmfMethod.direct, label: label, fields: { handle in
            bridge.messageSetDistroGroupSync(handle: handle, syncJson: syncJson, dHex: distro.deliveryHashHex,
                                             deviceHex: device)
        }) else {
            fail("\(label) was not sent to the distro: it could not be made")
            return
        }
        await outbox.owe(OwedEntry(
            id: DistroGroupSync.entryId(hashHex: hash), kind: .group,
            distro: distro.deliveryHashHex, distroKey: distro.publicKeyHex,
            msgHash: hash, packed: packed, label: label,
            sealed: sealed?.sealed, syncSig: sealed?.syncSig))
    }

    // MARK: A message received direct (RFed SPEC §17.15)

    /// A message this device took at its offline address: `sealed`, the sender's sealed
    /// message to `distro`, and the sender's `stamp`, with its LXMF hash `msgHash` as the
    /// unwrap read it. It is owed to RFed as a sent copy is (DESIGN_PRINCIPLES §3; James,
    /// 2026-11-17: "like sent copies"): signed for the Distro Sync proof once, now, with
    /// `signer`, the distro handle that opened it, then kept until the node proves it and
    /// uploaded as it came, after the pull at the next coming-up unless that pull brings it.
    /// Never throws.
    func oweDirect(distro: DistroInfo, signer: UInt64, msgHash: String, sealed: Data, stamp: Data) async {
        guard let outbox = ensureOutbox() else { return }
        refreshNode()
        let label = "the message \(msgHash.prefix(8)) received direct (§17.15)"
        let bridge = bridge
        let sig = await Task.detached(priority: .userInitiated) { () -> (Data?, String) in
            let sig = bridge.distroDirectSign(distroHandle: signer, sealed: sealed)
            // Read on this thread, at once: the Rust error slot is thread-local.
            return (sig, sig == nil ? DistroMessageFFI.rnsLastError() : "")
        }.value
        guard let syncSig = sig.0 else {
            fail("\(label) was not owed to the distro: no Distro Sync proof could be made (\(sig.1))")
            return
        }
        await outbox.owe(OwedEntry(
            id: "direct:\(msgHash)", kind: .direct,
            distro: distro.deliveryHashHex, distroKey: distro.publicKeyHex,
            msgHash: msgHash, packed: Data(), label: label,
            sealed: sealed, syncSig: syncSig, stamp: stamp))
    }

    /// RFed brought the message `msgHash`, in a pull or a live delivery: a message received
    /// direct with that hash is owed no more (§17.15). From any thread.
    nonisolated static func brought(_ msgHash: String) { PropagationLinkTarget.brought(msgHash) }

    /// A pull of the distro finished with every round answered: the messages received direct
    /// that it did not bring go now (§17.15). From any thread.
    nonisolated static func pulled() { PropagationLinkTarget.pulled() }

    private func fail(_ message: String) {
        print("[DistroOutbox] \(message)")
        lastError = message
    }

    /// Make a message from the distro to the distro (its key, the identity `signer`, signs it),
    /// set its fields with `fields`, pack and sign it once, and return its LXMF bytes and message
    /// hash (hex), and the message sealed for the distro sync proof with D's signature over it
    /// (RFed SPEC §17.13; DISTRO-SYNC-PROOF-DESIGN.md §5.1), made once here so that every upload
    /// of the entry carries the same sealed bytes. Nil, said, when making the message fails. A
    /// seal that fails is said as an error and the message is owed without it: it then goes the
    /// legacy way, without the proof, and RFed wakes the distro's devices for it as before (a
    /// message lost for want of its proof would be worse). The message is made DIRECT only so
    /// that packing needs no destination: it is never sent from here; only the bytes it packs to
    /// are kept. Runs on a detached task: signing is not the main actor's.
    private static func pack(
        bridge: RetichatBridge, distro: DistroInfo, signer: UInt64, title: String, content: String,
        method: UInt8, label: String, fields: @escaping @Sendable (UInt64) -> Bool
    ) async -> (Data, String, RetichatBridge.DistroSealed?)? {
        await Task.detached(priority: .userInitiated) { () -> (Data, String, RetichatBridge.DistroSealed?)? in
            guard let distroHash = Data(hexString: distro.deliveryHashHex), distroHash.count == 16 else { return nil }
            let handle = bridge.messageCreate(destHash: distroHash, sourceHash: distroHash, content: content, title: title,
                                              method: method, identityHandle: signer)
            guard handle != 0 else { return nil }
            defer { DistroMessageFFI.destroy(handle) }
            guard fields(handle) else {
                print("[DistroOutbox] setting the fields failed: \(DistroMessageFFI.rnsLastError())")
                return nil
            }
            guard let packed = bridge.messagePack(handle: handle), let hash = DistroMessageFFI.hash(handle) else {
                print("[DistroOutbox] packing failed: \(DistroMessageFFI.rnsLastError())")
                return nil
            }
            let sealed = bridge.distroSeal(distroHandle: signer, packed: packed)
            if sealed == nil {
                // Through the outbox's log, as its other errors: it also keeps the error for a
                // screen that shows it, since every upload of this entry now goes without the proof.
                DistroOutboxLog().error("\(label) could not be sealed for the distro sync proof "
                      + "(\(DistroMessageFFI.rnsLastError())): it is owed without the proof, and RFed wakes the "
                      + "distro's devices for it as before (RFed SPEC §17.13)")
            }
            return (packed, hash.hexString, sealed)
        }.value
    }
}
