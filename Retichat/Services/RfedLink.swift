//
//  RfedLink.swift
//  Retichat
//
//  `rfed.link`: one held link to each RFed node this device uses, carrying
//  every RFed operation both ways (RFed-spec-next RFed.md §3). Once the link
//  is up it identifies as this device and says `/hello` (§3.1, §3.2), and
//  app-links reports it ACTIVE only once the node accepts that hello: every
//  request after it is this device's at the node. The device's requests go as
//  requests on their path (`/channel/subscribe`, `/channel/publish`,
//  `/distro/pull`, ...). The node's pushes come back on the same link as
//  requests to `/channel/delivery` (a post) and `/lxmf/delivery` (an LXMF
//  message for this device or for its Distro); the taker's yes is the proof of
//  delivery, and app-links answers it in the standard's form (§3.4). The
//  router's LXMF propagation goes on the link too (RfedPropagationCarrier,
//  below), so this device holds no second link to the node's
//  `lxmf.propagation` (§8).
//
//  The hello's answer lists what the node holds for the device (§3.2); what
//  follows it is RfedHello's.
//
//  This app uses only nodes that announce version 3 (§11.1). A node chosen in
//  Settings that announces an old version gives way to the default node, and
//  the user is told (James, 2026-11-24: "Use the default"); a channel on an
//  old-version node moves to this device's node (RfedChannelClient).
//
//  Over a slow route the device holds no link (`holdsNoLink`, James
//  2026-11-05: "for LoRa/Slow connections we can't maintain a link to
//  RFed"): RFed wakes its own wake address instead of pushing, the link opens
//  for requests only, and it closes once none waits.
//

import Foundation

@MainActor
final class RfedLink {
    static let shared = RfedLink()

    /// The node's pushes (§3.4).
    nonisolated static let pushChannelDelivery = "/channel/delivery"
    nonisolated static let pushLxmf = "/lxmf/delivery"

    /// Nodes whose rfed.link this stack has set up.
    private var setUp = Set<String>()

    /// Others that follow a node's link status (the registrations owed on
    /// it): node → owner → handler. ConnectionStateManager keeps one status
    /// handler per destination, and on rfed.link that one is this object's.
    private var statusListeners: [String: [String: (UInt8) -> Void]] = [:]

    /// What runs on every ACTIVE edge of a link (owner → bind), with the
    /// node: the posts that waited for a link.
    private var binders: [String: (String) -> Void] = [:]

    /// Runs of requests (`holding`) under way on each node: hex → how many.
    private var runs: [String: Int] = [:]

    /// Each node's answer to the last hello it accepted, as
    /// `RfedProtocol.read` gives it (§3.2).
    private(set) var hellos: [String: [String: Any]] = [:]

    /// Whether this stack's connection to the home node has been judged
    /// (§6.5): at each start, by the round trip of its first link there.
    private var connectionJudged = false

    /// What follows an accepted hello (RfedHello, set by the app).
    private var helloTaker: ((String, [String: Any]) -> Void)?

    /// What a channel on an old-version node does (RfedChannelClient).
    private var oldNodeTaker: ((String) -> Void)?

    /// What starts the service again on a new home node (ChatRepository).
    private var homeNodeChanged: (() -> Void)?

    /// The nodes found in this process to announce an old version (§11.1).
    private var oldNodes = Set<String>()

    /// Who takes each push (path → handler). Called on a link worker thread,
    /// which waits for the answer: true only when this device now holds the
    /// item. Set by the services that hold what is pushed.
    nonisolated private static let pushHandlers = PushHandlers()

    private init() {}

    // MARK: - Setup by the services

    /// Take the pushes on `path` with `handler` (one per path, replaced on a
    /// repeat). `handler` runs on a link worker thread and answers in place.
    nonisolated static func setPushHandler(path: String, _ handler: @escaping @Sendable (Data) -> Bool) {
        pushHandlers.set(path, handler)
    }

    /// Run `bind(node)` on every ACTIVE edge of an rfed.link, as `owner`.
    func setBinder(owner: String, _ bind: @escaping (String) -> Void) {
        binders[owner] = bind
    }

    /// Hand each accepted hello, with its node, to `take`.
    func setHelloTaker(_ take: @escaping (String, [String: Any]) -> Void) {
        helloTaker = take
    }

    /// Hand each node found to announce an old version to `take`.
    func setOldNodeTaker(_ take: @escaping (String) -> Void) {
        oldNodeTaker = take
    }

    /// Start the service again with `restart` when the home node changes.
    func setHomeNodeChanged(_ restart: @escaping () -> Void) {
        homeNodeChanged = restart
    }

    /// Follow `nodeHex`'s rfed.link status as `owner` (one handler per
    /// owner, replaced on a repeat); nil removes it.
    func setStatusListener(nodeHex: String, owner: String, _ handler: ((UInt8) -> Void)?) {
        let node = Self.normal(nodeHex)
        if let handler {
            statusListeners[node, default: [:]][owner] = handler
        } else {
            statusListeners[node]?.removeValue(forKey: owner)
        }
    }

    // MARK: - The link

    nonisolated static func normal(_ nodeHex: String) -> String {
        nodeHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The `rfed.link` destination hash of `nodeHex`.
    nonisolated static func destHash(nodeHex: String) -> Data? {
        let hex = RfedChannelClient.rfedDestHash(identityHashHex: normal(nodeHex), app: "rfed", aspects: ["link"])
        guard hex.count == 32, let dest = Data(hexString: hex) else { return nil }
        return dest
    }

    /// Whether `nodeHex`'s announce is held and is not version 3's (§11.1).
    /// A node not heard yet is not taken for old: its hello will tell.
    nonisolated static func announcesOldVersion(nodeHex: String) -> Bool {
        guard let node = RfedProtocol.node(identityHex: normal(nodeHex)) else { return false }
        return node.heard && !node.usable
    }

    /// Set up the link to `nodeHex` (once per node and stack) and start
    /// opening it. Returns its destination hash, or nil with no stack, a bad
    /// node hash, or a node of an old version.
    @discardableResult
    func ensure(nodeHex: String) -> Data? {
        let node = Self.normal(nodeHex)
        guard let dest = Self.destHash(nodeHex: node) else { return nil }
        guard !Self.announcesOldVersion(nodeHex: node) else {
            oldVersion(node: node)
            return nil
        }
        let csm = ConnectionStateManager.shared
        if !setUp.contains(node) {
            let ok = csm.setAppLinkOutboundSetup(
                destHash: dest, identify: true, paths: [Self.pushChannelDelivery, Self.pushLxmf]
            ) { path, data in
                RfedLink.onPush(path: path, data: data)
            }
            guard ok else {
                print("[RfedLink] rfed.link setup refused for \(node.prefix(8)): \(RetichatBridge.shared.rnsLastError() ?? "no stack")")
                return nil
            }
            setUp.insert(node)
            csm.setAppLinkStatusHandler(destHash: dest) { [weak self] status in
                self?.onStatus(node: node, status: status)
            }
            // §3.1: the hello on each new link, after its identify. The node
            // serves this device here (`active`); a backup's silent
            // registration comes with stage 7 of the move.
            RfedProtocol.setHello(nodeLink: dest, active: true, since: nil) { json in
                Task { @MainActor in RfedLink.shared.helloAnswered(node: node, json: json) }
            }
            RfedPropagationCarrier.shared.sync(nodeHex: node)
        }
        if csm.appLinkStatus(destHash: dest) != 3 {
            csm.openHeldAppLink(destHash: dest, app: "rfed", aspects: ["link"])
        }
        return dest
    }

    /// The link's status (3 is ACTIVE), 0 with no node.
    func status(nodeHex: String) -> Int32 {
        guard let dest = Self.destHash(nodeHex: nodeHex) else { return 0 }
        return ConnectionStateManager.shared.appLinkStatus(destHash: dest)
    }

    /// A request on `nodeHex`'s rfed.link. Returns the answer's bytes, or nil
    /// when the link or the request failed inside the 5 s budget.
    func request(nodeHex: String, path: String, payload: Data) async -> Data? {
        guard let dest = ensure(nodeHex: nodeHex) else { return nil }
        let answer = await ConnectionStateManager.shared.appLinkSend(
            destHash: dest, app: "rfed", aspects: ["link"], path: path, payload: payload)
        closeIfIdle(nodeHex: nodeHex, dest: dest)
        return answer
    }

    /// The cost of a post at `nodeHex` (§4.2): a VIP's own, from the node's
    /// last hello, else the cost its announce gives (§2); nil when neither is
    /// known, or the node asks none.
    func postCost(nodeHex: String) -> Int? {
        let node = Self.normal(nodeHex)
        if let vip = hellos[node]?["vip_cost"] as? Int { return vip }
        return RfedProtocol.node(identityHex: node)?.cost
    }

    /// Ask the network for `nodeHex`'s announce: a post refused
    /// `stamp_invalid` may have met a cost the node has changed (§4.2).
    func askForAnnounce(nodeHex: String) {
        guard let dest = Self.destHash(nodeHex: nodeHex) else { return }
        _ = RetichatBridge.shared.transportRequestPath(destHash: dest)
    }

    /// Whether this device holds no link to `nodeHex`: its route was measured
    /// slow (ConnectionStateManager.slowRouteSend) and it hosts its own wake
    /// address (MeshWake.swift), so RFed wakes it when something waits. Then
    /// nothing opens the link just to be pushed to.
    func holdsNoLink(nodeHex: String) -> Bool {
        guard let dest = Self.destHash(nodeHex: nodeHex) else { return false }
        return ConnectionStateManager.shared.appLinkRouteSpeed(destHash: dest) == 2
            && RfedNotifyRegistrar.shared.hostsMeshRelay
    }

    /// Run `run`, a run of requests to `nodeHexes` sent one after another,
    /// holding each node's link from one request to the next: a link this
    /// device doesn't hold (`holdsNoLink`) closes when the run ends, not
    /// between its requests (staging, 2026-11-05: closed after each channel
    /// pull, every pull opened a link of its own over LoRa).
    func holding<T>(nodeHexes: [String], _ run: () async -> T) async -> T {
        let nodes = Set(nodeHexes.map { Self.normal($0) })
        for node in nodes { runs[node, default: 0] += 1 }
        defer {
            for node in nodes {
                let left = (runs[node] ?? 1) - 1
                runs[node] = left > 0 ? left : nil
                if let dest = Self.destHash(nodeHex: node) { closeIfIdle(nodeHex: node, dest: dest) }
            }
        }
        return await run()
    }

    /// After a request or a run: a link this device doesn't hold closes once
    /// no run holds it and no other request waits its turn on it.
    private func closeIfIdle(nodeHex: String, dest: Data) {
        let csm = ConnectionStateManager.shared
        guard holdsNoLink(nodeHex: nodeHex), runs[Self.normal(nodeHex)] == nil, csm.slowRouteIdle(destHash: dest),
              csm.appLinkStatus(destHash: dest) != 0 else { return }
        print("[RfedLink] \(nodeHex.prefix(8)): slow route, no request waiting: link closed; RFed wakes this device")
        csm.closeAppLink(destHash: dest)
    }

    /// The stack stopped: the next stack sets every link up again. The
    /// binders and push handlers stay: their services outlive the stack.
    func reset() {
        setUp.removeAll()
        statusListeners.removeAll()
        hellos.removeAll()
        connectionJudged = false
    }

    private func onStatus(node: String, status: UInt8) {
        for handler in Array((statusListeners[node] ?? [:]).values) { handler(status) }
        guard status == 3 else { return }
        judgeConnection(node: node)
        // The path response before the link carried the node's announces.
        RfedPropagationCarrier.shared.sync(nodeHex: node)
        for owner in binders.keys.sorted() { binders[owner]?(node) }
    }

    /// §6.5: the first link of this start to the home node says whether the
    /// connection is a low data rate one, by the round trip Reticulum
    /// measured as it came up (app-links' route speed, over 1 s slow). Then
    /// the device hosts its wake address, as with a mesh radio, and its relay
    /// with no bridge goes to the node. The 1 s only sorts: nothing waits on it.
    private func judgeConnection(node: String) {
        guard !connectionJudged, node == Self.normal(UserPreferences.shared.effectiveRfedNodeIdentityHash),
              let dest = Self.destHash(nodeHex: node) else { return }
        connectionJudged = true
        let slow = ConnectionStateManager.shared.appLinkRouteSpeed(destHash: dest) == 2
        print("[RfedLink] \(node.prefix(8)): \(slow ? "a low data rate connection (round trip over 1 s): this device hosts its wake address" : "a fast connection")")
        if slow { RfedNotifyRegistrar.shared.hostWake() }
    }

    /// The node's answer to the hello on a new link (§3.2). A hello not
    /// accepted closed the link (app-links), and the next event opens the next.
    private func helloAnswered(node: String, json: String) {
        let answer = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        guard answer["ok"] as? Bool == true else {
            hellos[node] = nil
            print("[RfedLink] \(node.prefix(8)): hello not accepted (\(answer["reason"] as? String ?? "an unreadable answer"))")
            if Self.announcesOldVersion(nodeHex: node) { oldVersion(node: node) }
            return
        }
        hellos[node] = answer
        helloTaker?(node, answer)
    }

    /// `node` announces an old version, which this app does not use (§11.1):
    /// its link is closed, and a channel there moves to this device's node.
    /// The node chosen in Settings gives way to the default, the user is told,
    /// and the service starts again on the default (James, 2026-11-24: "Use
    /// the default").
    private func oldVersion(node: String) {
        guard oldNodes.insert(node).inserted else { return }
        let version = RfedProtocol.node(identityHex: node)?.version
        print("[RfedLink] \(node.prefix(8)) announces version \(version.map(String.init) ?? "unknown"): an old-version node, not used (§11.1)")
        if let dest = Self.destHash(nodeHex: node), setUp.contains(node) {
            ConnectionStateManager.shared.closeAppLink(destHash: dest)
        }
        let prefs = UserPreferences.shared
        let chosen = UserPreferences.normalizedHex(prefs.rfedNodeIdentityHash)
        if chosen == node, node != UserPreferences.defaultRfedNodeIdentityHash {
            prefs.rfedNodeIdentityHash = ""
            print("[RfedLink] the chosen node \(node.prefix(8)) is of an old version: the default node \(UserPreferences.defaultRfedNodeIdentityHash.prefix(8)) is used")
            RfedDistroClient.shared.post(notice: "Your RFed node runs an older version, so Retichat now uses its default node")
            homeNodeChanged?()
            return
        }
        oldNodeTaker?(node)
    }

    /// A push from the node. True only when this device now holds the item;
    /// false is a refusal, `[false, "failed"]` on the link (§3.4). Runs on a
    /// link worker thread.
    nonisolated private static func onPush(path: String, data: Data) -> Bool {
        guard let handler = pushHandlers.get(path) else {
            print("[RfedLink] push on \(path) with no taker: refused")
            return false
        }
        return handler(data)
    }

    /// Push handlers, read on the link worker threads.
    nonisolated private final class PushHandlers: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [String: @Sendable (Data) -> Bool] = [:]
        func set(_ path: String, _ handler: @escaping @Sendable (Data) -> Bool) {
            lock.lock(); handlers[path] = handler; lock.unlock()
        }
        func get(_ path: String) -> (@Sendable (Data) -> Bool)? {
            lock.lock(); defer { lock.unlock() }
            return handlers[path]
        }
    }
}

/// `HeldLinkOps` for a registration owed on rfed.link: the request on `path`
/// is its delivery proof when the node answers `[true]` (§3.3). The link is
/// shared, so it is never closed for one registration.
@MainActor
final class RfedLinkHeldOps: HeldLinkOps {
    private let nodeHex: String
    private let path: String
    private let owner: String

    init(nodeHex: String, path: String) {
        self.nodeHex = RfedLink.normal(nodeHex)
        self.path = path
        self.owner = "held \(path)"
    }

    func status(_ destHash: Data) -> Int32 { RfedLink.shared.status(nodeHex: nodeHex) }
    func openHeld(_ destHash: Data, app: String, aspects: [String]) { RfedLink.shared.ensure(nodeHex: nodeHex) }
    func close(_ destHash: Data) {}
    func setStatusHandler(_ destHash: Data, _ handler: @escaping (UInt8) -> Void) {
        RfedLink.shared.setStatusListener(nodeHex: nodeHex, owner: owner, handler)
    }
    func sendData(_ destHash: Data, app: String, aspects: [String], payload: Data) async -> Bool {
        let answer = await RfedLink.shared.request(nodeHex: nodeHex, path: path, payload: payload)
        return RfedProtocol.accepted(path, answer).ok
    }
    func inOneRun(_ run: () async -> Void) async {
        await RfedLink.shared.holding(nodeHexes: [nodeHex], run)
    }
}

/// The router's LXMF propagation on rfed.link (RFed-spec-next RFed.md §8):
/// every node of this standard takes LXMF's upload and get as requests on its
/// link, so this device holds one link to the node and none to its
/// `lxmf.propagation`. The carrier itself is app-links' (retichat-ffi
/// `rfed_carrier`): it goes on the held link, and the router stamps each
/// upload at the cost the carrier gives, LXMF's cost at the node less its
/// flexibility, read from the node's `lxmf.propagation` announce (§8; 8 at a
/// node of this standard). Until that announce is heard no carrier is set:
/// the path is asked for, and the announce's arrival sets it (`heard`).
@MainActor
final class RfedPropagationCarrier {
    static let shared = RfedPropagationCarrier()

    /// The `lxmf.propagation` the carrier is set for (hex), and its cost.
    private(set) var carried: String?
    private var carriedCost: UInt32?

    private var listening = false

    private init() {}

    /// Whether the router's propagation to `node` (an `lxmf.propagation`
    /// hash) goes on rfed.link.
    func carries(_ node: Data) -> Bool { carried == node.hexString }

    /// Set the router's carrier to `nodeHex`'s rfed.link at the cost LXMF's
    /// announce there asks, or take it away from a node of an old version;
    /// only for the node this device propagates through (Settings, else the
    /// default). True when the carrier is set.
    @discardableResult
    func sync(nodeHex: String, client given: LxmfClient? = nil) -> Bool {
        listen()
        let node = RfedLink.normal(nodeHex)
        // Only the node this device propagates through decides: it also links
        // to the nodes its channels live on.
        guard node == RfedLink.normal(UserPreferences.shared.effectiveRfedNodeIdentityHash),
              let client = given ?? ConnectionStateManager.shared.registeredLxmfClient,
              let identity = Data(hexString: node), identity.count == 16 else { return false }
        let known = RfedProtocol.node(identityHex: node)
        var cost: UInt32?
        if let known, !(known.heard && !known.usable), let asks = known.lxmfAsks {
            cost = UInt32(max(0, asks))
        }
        if cost == nil, known?.lxmfAsks == nil {
            // LXMF's terms are read from its announce (§8): asked for here,
            // and its arrival calls this again.
            if let propagation = known?.propagation {
                _ = RetichatBridge.shared.transportRequestPath(destHash: propagation)
            }
        }
        // Set on every call: a new stack's router has none.
        let set = client.setRfedCarrier(nodeIdentity: cost != nil ? identity : nil, stampCost: cost ?? 0)
        let was = (carried, carriedCost)
        carried = set && cost != nil ? known?.propagation.hexString : nil
        carriedCost = carried != nil ? cost : nil
        if carried != was.0 || carriedCost != was.1 {
            print("[RfedPropagation] \(node.prefix(8)): LXMF propagation \(carried != nil ? "on rfed.link, stamped at \(cost ?? 0)" : "not carried: LXMF's terms there not heard yet")")
            // What the distro outbox owes follows the propagation to its link.
            DistroOutboxRuntime.linkChanged()
        }
        return carried != nil
    }

    /// Each `lxmf.propagation` announce heard with LXMF's terms syncs the
    /// carrier for its node: the event the carrier waits for.
    private func listen() {
        guard !listening else { return }
        listening = true
        RfedProtocol.onPropagationHeard { node in
            Task { @MainActor in RfedPropagationCarrier.shared.sync(nodeHex: node) }
        }
    }
}
