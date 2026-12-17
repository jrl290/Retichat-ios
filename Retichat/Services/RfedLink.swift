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
//  The backup node (§7, RfedBackup.swift): its link says a silent hello
//  while the backup is not activated. While it is, the backup is the node in
//  use: a request, a status or a post's cost asked of the home node is the
//  backup's (`serving`), so every service follows it with no change of its
//  own. Each hello's outcome, each answer and push from home, and each link
//  that goes down are told to RfedBackup, which finds home down by them.
//
//  A request that home's link leaves unanswered within its 5 s closes that
//  link and links home again, once, on that event (RfedHomeRelink.swift,
//  James 2026-11-30: home stopped answering on the links it already held,
//  while a new link was answered at once). That close is no link going down:
//  RfedBackup is not told of it.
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

    /// Each node's link generation and relink mark (RfedHomeRelink): hex →
    /// state. Only home's link is ever linked again.
    private var relinks: [String: RfedHomeRelink] = [:]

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

    /// The node a request for `nodeHex` goes to: the backup node in place of
    /// the home node while the backup is activated (RFed-spec-next RFed.md
    /// §7.3: "post through the node it is linked to"), else `nodeHex` itself.
    static func serving(_ nodeHex: String) -> String {
        let node = normal(nodeHex)
        let prefs = UserPreferences.shared
        return node == normal(prefs.effectiveRfedNodeIdentityHash) ? normal(prefs.rfedNodeInUse) : node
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
                RfedLink.onPush(path: path, data: data, from: node)
            }
            guard ok else {
                print("[RfedLink] rfed.link setup refused for \(node.prefix(8)): \(RetichatBridge.shared.rnsLastError() ?? "no stack")")
                return nil
            }
            setUp.insert(node)
            csm.setAppLinkStatusHandler(destHash: dest) { [weak self] status in
                self?.onStatus(node: node, status: status)
            }
            RfedPropagationCarrier.shared.sync(nodeHex: node)
        }
        // At each call: a link opened from now on says the hello wanted there now.
        applyHello(node: node, dest: dest)
        if csm.appLinkStatus(destHash: dest) != 3 {
            csm.openHeldAppLink(destHash: dest, app: "rfed", aspects: ["link"])
        }
        return dest
    }

    /// §3.1: the hello on each new link to `node`, after its identify, as
    /// RfedBackup wants it there: active where this device is served, silent
    /// at its backup node while the backup is not activated, with `since` at
    /// the hello that activates it (§3.2, §7.3); none where `/forget` goes in
    /// its place (§3.6).
    private func applyHello(node: String, dest: Data) {
        guard let hello = RfedBackup.shared.helloAt(node) else {
            RfedProtocol.clearHello(nodeLink: dest)
            return
        }
        // Each answer says which hello it answers: the last hello decides at the node (§3.2).
        let active = hello.active
        RfedProtocol.setHello(nodeLink: dest, active: hello.active, since: hello.since) { json in
            Task { @MainActor in RfedLink.shared.helloAnswered(node: node, json: json, active: active) }
        }
    }

    /// The hello a link set up to `nodeHex` says when it opens again, set as
    /// RfedBackup wants it now (an app-links reopen says it).
    func refreshHello(nodeHex: String) {
        let node = Self.normal(nodeHex)
        guard setUp.contains(node), let dest = Self.destHash(nodeHex: node) else { return }
        applyHello(node: node, dest: dest)
    }

    /// Say at `nodeHex` the hello RfedBackup wants there now: again on the
    /// link held there (§10), else as the opening of a new link. `.opening`
    /// while a link there is opening, whose hello may have gone before this
    /// one was wanted: its answer says which it was (RfedBackup). A hello
    /// said is told to RfedBackup, which counts those in flight.
    @discardableResult
    func sayHello(nodeHex: String) -> RfedHelloSaid {
        let node = Self.normal(nodeHex)
        guard let dest = Self.destHash(nodeHex: node) else { return .notSaid }
        let status = ConnectionStateManager.shared.appLinkStatus(destHash: dest)
        // Set up with the hello wanted now, for a link that opens; one down is opened.
        guard ensure(nodeHex: node) != nil else { return .notSaid }
        let said: RfedHelloSaid = RfedProtocol.helloAgain(nodeLink: dest) ? .said
            : (status == 1 || status == 2 ? .opening : .said)
        if said == .said { RfedBackup.shared.helloSaid(node: node) }
        return said
    }

    /// Close the link to `nodeHex`: the backup's after its silent hello's run,
    /// a node's given up after its `/forget` (§7.3).
    func close(nodeHex: String) {
        guard let dest = Self.destHash(nodeHex: nodeHex) else { return }
        ConnectionStateManager.shared.closeAppLink(destHash: dest)
    }

    /// The link's status (3 is ACTIVE), 0 with no node: the backup's in place
    /// of home's while the backup is activated (`serving`).
    func status(nodeHex: String) -> Int32 {
        guard let dest = Self.destHash(nodeHex: Self.serving(nodeHex)) else { return 0 }
        return ConnectionStateManager.shared.appLinkStatus(destHash: dest)
    }

    /// A request on `nodeHex`'s rfed.link, the backup's in place of home's
    /// while the backup is activated (`serving`). Returns the answer's bytes,
    /// or nil when the link or the request failed inside the 5 s budget.
    /// One that home's link leaves unanswered links home again, once, and is
    /// not sent again (`relinkIfUnanswered`).
    func request(nodeHex: String, path: String, payload: Data) async -> Data? {
        let node = Self.serving(nodeHex)
        guard let dest = ensure(nodeHex: node) else { return nil }
        // The link it goes on: an outcome from a link replaced since counts for nothing.
        let sentOn = linkGeneration(node)
        let outcome = await ConnectionStateManager.shared.appLinkRequest(
            destHash: dest, app: "rfed", aspects: ["link"], path: path, payload: payload)
        let answer = outcome.answer
        // An answer from home: when the device last heard from it (§7.3, `since`).
        if answer != nil { RfedBackup.shared.heard(from: node) }
        relinkIfUnanswered(node: node, dest: dest, path: path, outcome: outcome, sentOn: sentOn)
        closeIfIdle(nodeHex: node, dest: dest)
        return answer
    }

    /// The generation of `node`'s link that a request goes on now
    /// (RfedHomeRelink), kept from here on so a stop of the stack ends it.
    private func linkGeneration(_ node: String) -> UInt64 {
        if relinks[node] == nil { relinks[node] = RfedHomeRelink() }
        return relinks[node]?.generation ?? 0
    }

    /// After a request on `node`'s link (James, 2026-11-30, "Yes, fix them";
    /// RfedHomeRelink): one that home's link, while home is the node in use,
    /// left unanswered within its own deadline (5 s, a fast route) closes
    /// that link and links home again: once, on this event, with no timer.
    /// The request is not sent again; the next event or the user's next
    /// action uses the new link, which says its hello as every new link does.
    /// That link is marked: a request on it with no answer is handled as
    /// before, until one other than its hello is answered. Not while
    /// RfedBackup judges home's link: the hello said there decides.
    private func relinkIfUnanswered(node: String, dest: Data, path: String,
                                    outcome: AppLinkRequestOutcome, sentOn: UInt64) {
        let prefs = UserPreferences.shared
        let home = Self.normal(prefs.effectiveRfedNodeIdentityHash)
        // Home's link while home is the node in use: not the backup's while it serves.
        let homeInUse = node == home && Self.normal(prefs.rfedNodeInUse) == home
        let seen = RfedHomeRelink.Outcome(outcome)
        let decision = relinks[node, default: RfedHomeRelink()].decide(
            seen, sentOn: sentOn, homeInUse: homeInUse, judging: RfedBackup.shared.judgingHome)
        let said = "[RfedLink] \(node.prefix(8)): \(path)"
        switch decision {
        case .relink:
            print("\(said) got no answer within its 5 s on home's link: that link is closed and home linked again, once; the request is not sent again")
            let csm = ConnectionStateManager.shared
            // app-links reports the close of a link it holds at once, as NONE:
            // that event is this close's, no link that went down (onStatus).
            relinks[node, default: RfedHomeRelink()].closing(reported: csm.appLinkStatus(destHash: dest) != 0)
            csm.closeAppLink(destHash: dest)
            // A fresh link: it identifies and says its hello as every new link does (§3.1).
            ensure(nodeHex: node)
        case .markEnded:
            print("\(said) answered on the link opened after a request got no answer: a later one with no answer may link home again")
        case .nothing(.marked):
            print("\(said) got no answer on the link opened after one before it got none: not linked again, handled as before")
        case .nothing(.judging):
            print("\(said) got no answer while home's link is judged (a start or a wake): its hello decides; not linked again")
        case .nothing(.oldLink) where seen == .unanswered:
            print("\(said) got no answer on a link already replaced (linked again, or gone down since): nothing more")
        case .nothing:
            break
        }
    }

    /// The cost of a post at `nodeHex` (§4.2), at the node in use in place of
    /// home (`serving`): a VIP's own, from the node's last hello, else the
    /// cost its announce gives (§2); nil when neither is known, or the node
    /// asks none.
    func postCost(nodeHex: String) -> Int? {
        let node = Self.serving(nodeHex)
        if let vip = hellos[node]?["vip_cost"] as? Int { return vip }
        return RfedProtocol.node(identityHex: node)?.cost
    }

    /// Ask the network for `nodeHex`'s announce (the node in use's in place
    /// of home's): a post refused `stamp_invalid` may have met a cost the
    /// node has changed (§4.2).
    func askForAnnounce(nodeHex: String) {
        guard let dest = Self.destHash(nodeHex: Self.serving(nodeHex)) else { return }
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
        // The links the run's requests go on: the backup's in place of home's while it is activated.
        let nodes = Set(nodeHexes.map { Self.serving($0) })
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
        // An outcome still to come is from a link of the stopped stack.
        for node in Array(relinks.keys) { relinks[node]?.stackStopped() }
    }

    private func onStatus(node: String, status: UInt8) {
        for handler in Array((statusListeners[node] ?? [:]).values) { handler(status) }
        // Down (DISCONNECTED, or none): home's link at a start or a wake that
        // never came up is home down; a hello said there gets no answer
        // (RfedBackup, §7.3). An old-version node gives way instead (below).
        // The close that links home again is no link that went down
        // (RfedHomeRelink): RfedBackup is not told of it.
        if status == 4 || status == 0 {
            if relinks[node, default: RfedHomeRelink()].linkDown(closed: status == 0) {
                print("[RfedLink] \(node.prefix(8)): home's old link, closed to link home again, is down: not counted as a link that went down")
            } else if !Self.announcesOldVersion(nodeHex: node) {
                RfedBackup.shared.linkDown(node: node)
            }
        }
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
    private func helloAnswered(node: String, json: String, active: Bool) {
        let answer = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        // Each outcome to RfedBackup (§7.3): home's tells when the device last
        // heard from it, and whether it is down (a refusal is an answer, no
        // answer is down); the backup's, what follows there. An old-version
        // node's unanswered hello is no home down: that node gives way (below).
        if answer["ok"] as? Bool == true || !Self.announcesOldVersion(nodeHex: node) {
            RfedBackup.shared.helloOutcome(node: node, answer: answer, active: active)
        }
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
        if RfedBackup.shared.isBackup(node) {
            // Its link is not made (ensure): no backup is used until another is chosen.
            print("[RfedLink] the backup node \(node.prefix(8)) announces an old version: not used as backup (§11.1)")
            return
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

    /// A push from `node`. True only when this device now holds the item;
    /// false is a refusal, `[false, "failed"]` on the link (§3.4). Runs on a
    /// link worker thread.
    nonisolated private static func onPush(path: String, data: Data, from node: String) -> Bool {
        // A push on home's link: when the device last heard from it (§7.3, `since`).
        Task { @MainActor in RfedBackup.shared.heard(from: node) }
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

    /// The fetch from LXMF owed until the carrier is set for the node in use
    /// (`owe`), and what runs it.
    private var owed = OwedLxmfFetch()
    private var owedFetch: (@MainActor () async -> Void)?

    private init() {}

    /// Whether the router's propagation to `node` (an `lxmf.propagation`
    /// hash) goes on rfed.link.
    func carries(_ node: Data) -> Bool { carried == node.hexString }

    /// Whether a fetch from LXMF at `nodeHex`, the node in use, waits for its
    /// carrier: the router propagates through that node's own
    /// `lxmf.propagation` (no override in Settings), no carrier is set for it,
    /// and LXMF's terms there are still to be heard (§8), the announce `sync`
    /// sets the carrier on.
    func awaitsTerms(nodeHex: String) -> Bool {
        guard let known = RfedProtocol.node(identityHex: RfedLink.normal(nodeHex)),
              !(known.heard && !known.usable), known.lxmfAsks == nil else { return false }
        let propagation = known.propagation.hexString
        return carried != propagation
            && RfedLink.normal(UserPreferences.shared.effectiveLxmfPropagationHash) == propagation
    }

    /// Owe `fetch` to `nodeHex` until the carrier is set for it, the event of
    /// its `lxmf.propagation` announce (`sync`), and run it then, once. Not on
    /// a link of the router's own: at the switch to the backup such a fetch
    /// went before the backup's terms came, failed, and nothing fetched again
    /// (the Android check on the M5, 2026-11-25). One is owed: a later one
    /// takes its place.
    func owe(nodeHex: String, _ fetch: @escaping @MainActor () async -> Void) {
        owed.owe(RfedLink.normal(nodeHex))
        owedFetch = fetch
        print("[RfedPropagation] \(nodeHex.prefix(8)): LXMF's fetch owed until its carrier is set (LXMF's terms there not heard yet)")
    }

    /// The node in use is `nodeHex` now (RfedBackup): a fetch owed to another is dropped.
    func nodeInUse(_ nodeHex: String) {
        owed.nodeInUse(RfedLink.normal(nodeHex))
        if owed.node == nil { owedFetch = nil }
    }

    /// The stack stopped: the fetch owed on it goes with it.
    func stackStopped() {
        owed.drop()
        owedFetch = nil
    }

    /// Set the router's carrier to `nodeHex`'s rfed.link at the stamp LXMF's
    /// announce there calls for (`lxmfStamps`), or take it away from a node of an old version;
    /// only for the node this device propagates through (Settings, else the
    /// default; the backup node in its place while the backup is activated,
    /// RFed-spec-next RFed.md §7.3). True when the carrier is set.
    @discardableResult
    func sync(nodeHex: String, client given: LxmfClient? = nil) -> Bool {
        listen()
        let node = RfedLink.serving(nodeHex)
        // Only the node this device propagates through decides: it also links
        // to the nodes its channels live on.
        guard node == RfedLink.normal(UserPreferences.shared.rfedNodeInUse),
              let client = given ?? ConnectionStateManager.shared.registeredLxmfClient,
              let identity = Data(hexString: node), identity.count == 16 else { return false }
        let known = RfedProtocol.node(identityHex: node)
        var cost: UInt32?
        if let known, !(known.heard && !known.usable), let stamps = known.lxmfStamps {
            cost = UInt32(max(0, stamps))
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
        // The fetch owed to this node goes now that its carrier is set: once.
        if carried != nil, owed.carrierSet(for: node), let fetch = owedFetch {
            owedFetch = nil
            print("[RfedPropagation] \(node.prefix(8)): carrier set; the LXMF fetch owed to it goes now")
            Task { await fetch() }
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

// BEGIN OwedLxmfFetch

/// The fetch from LXMF that a hello's run owes the node in use while its
/// carrier is not set (RFed-spec-next RFed.md §8: LXMF's terms there come with
/// the node's `lxmf.propagation` announce, the event RfedPropagationCarrier
/// waits for). One owed at a time: it goes once, when the carrier is set for
/// that node, and is dropped when the node in use changes or the stack stops.
/// No timer and no retry (DESIGN_PRINCIPLES §3). Foundation only:
/// tests/OwedLxmfFetchTests.swift runs it.
nonisolated struct OwedLxmfFetch: Equatable {
    /// The node the fetch is owed to (identity hex), nil for none.
    private(set) var node: String?

    /// Owe the fetch to `node`; one is owed, so a later one takes its place.
    mutating func owe(_ node: String) {
        self.node = node
    }

    /// The carrier is set for `node`: true when the fetch owed to it goes
    /// now, after which none is owed.
    mutating func carrierSet(for node: String) -> Bool {
        guard self.node == node else { return false }
        self.node = nil
        return true
    }

    /// The node in use is `node` now: a fetch owed to another is dropped.
    mutating func nodeInUse(_ node: String) {
        if self.node != node { self.node = nil }
    }

    /// The stack stopped: what its runs owed goes with it.
    mutating func drop() {
        node = nil
    }
}

// END OwedLxmfFetch
