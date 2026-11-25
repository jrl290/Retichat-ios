//
//  RfedHello.swift
//  Retichat
//
//  What follows a hello the node accepted (RFed-spec-next RFed.md §3.2). The
//  answer lists the device's channels, Distro registrations and relays at
//  the node, and what waits there for it. The device compares those lists
//  with its own and sends only the differences, then pulls what waits that it
//  still wants. Nothing else is said at a start: this takes the place of the
//  per-channel re-subscription and the stream opens.
//
//  In James's order (2026-11-05: "distro and propagation should be first"):
//  the Distro first, its registration and its queue, so that a sibling's join
//  or leave of a channel is applied before any channel is subscribed again
//  (DESIGN_PRINCIPLES §5); then the relays; then LXMF; then the channels,
//  their differences reckoned after the Distro's queue. One run at a time on
//  a node, holding its link from one request to the next
//  (RfedLink.holding); a hello accepted during a run is run after it. Over
//  a slow route only the channels with push on are pulled: the others wait
//  until they are opened (RfedChannelClient.pullDeferred).
//
//  A run waits until the channel list is loaded and the Distro client holds
//  its stack (`ready`): with the list still empty, the answer would read as
//  "unsubscribe them all".
//
//  The backup node holds the home node's lists (RFed-spec-next RFed.md
//  §7.1). While the backup is activated its hello is followed by the whole
//  run, as home's; its silent hello, and a node given up, are RfedBackup's
//  (`takes`): the differences alone (`bringInStep`), or what waits pulled
//  (`pullWaiting`), and the link closed.
//

import Foundation

@MainActor
final class RfedHello {
    static let shared = RfedHello()

    private weak var repository: ChatRepository?
    private weak var channels: RfedChannelClient?
    private var channelsLoaded = false

    /// The nodes with a run under way, and the hello each has waiting.
    private var running = Set<String>()
    private var waiting: [String: [String: Any]] = [:]

    /// Those waiting for a node's run to end (`collect`).
    private var runEnded: [String: [CheckedContinuation<Void, Never>]] = [:]

    private init() {
        RfedLink.shared.setHelloTaker { [weak self] node, answer in
            self?.take(node: node, answer: answer)
        }
    }

    /// The repository, at each stack start: LXMF's get is its.
    func attach(repository: ChatRepository) {
        self.repository = repository
    }

    /// The channel client, once its channel list is loaded: the runs that
    /// waited for it go now.
    func attach(channels: RfedChannelClient) {
        self.channels = channels
        channelsLoaded = true
        for node in Array(waiting.keys) where !running.contains(node) {
            if let answer = waiting.removeValue(forKey: node) { take(node: node, answer: answer) }
        }
    }

    private var ready: Bool { channelsLoaded && repository?.lxmfClient != nil }

    private func take(node: String, answer: [String: Any]) {
        guard ready, !running.contains(node) else {
            waiting[node] = answer
            if !ready { print("[RfedHello] \(node.prefix(8)): the hello's answer waits for the channel list and the stack") }
            return
        }
        running.insert(node)
        RfedBackup.shared.runStarted(node: node)
        Task {
            var next: [String: Any]? = answer
            while let hello = next {
                await RfedLink.shared.holding(nodeHexes: [node]) { await self.run(node: node, hello: hello) }
                next = waiting.removeValue(forKey: node)
            }
            running.remove(node)
            for waiter in runEnded.removeValue(forKey: node) ?? [] { waiter.resume() }
            // After the run that follows a hello at home, the backup is
            // brought in step when due (RfedBackup, §7.3).
            RfedBackup.shared.runEnded(node: node)
        }
    }

    /// Say the hello to `nodeHex` again on its link, or open one (whose hello
    /// is said on it), and return once the run its answer starts has ended,
    /// or the link closed first: how a device holding no link collects what
    /// RFed holds (RfedCollect, on a wake or at the 6-hour check).
    func collect(nodeHex: String) async {
        let node = RfedLink.normal(nodeHex)
        guard RfedLink.destHash(nodeHex: node) != nil else { return }
        await withCheckedContinuation { (ended: CheckedContinuation<Void, Never>) in
            runEnded[node, default: []].append(ended)
            RfedLink.shared.setStatusListener(nodeHex: node, owner: "collect") { [weak self] status in
                // Closed (none), or down (a link that never came up, or whose
                // hello went unanswered or was refused): its run never comes.
                guard status == 0 || status == 4, let self, !self.running.contains(node) else { return }
                RfedLink.shared.setStatusListener(nodeHex: node, owner: "collect", nil)
                for waiter in self.runEnded.removeValue(forKey: node) ?? [] { waiter.resume() }
            }
            // The hello on the link up, or on one opened for it: this node's
            // own link, even home's while the backup serves in its place.
            if running.contains(node) {
                // The run under way may have pulled before this was asked:
                // the hello again brings what came since.
                _ = RfedLink.shared.sayHello(nodeHex: node)
            } else if RfedLink.shared.sayHello(nodeHex: node) == .notSaid {
                self.done(node)
            }
        }
    }

    private func done(_ node: String) {
        RfedLink.shared.setStatusListener(nodeHex: node, owner: "collect", nil)
        for waiter in runEnded.removeValue(forKey: node) ?? [] { waiter.resume() }
    }

    // MARK: - One run

    private func run(node: String, hello: [String: Any]) async {
        // The backup's silent hello, and a node given up, are RfedBackup's (§7.3).
        if RfedBackup.shared.takes(node: node) {
            await RfedBackup.shared.answered(node: node, hello: hello)
            return
        }
        // Home's lists: at home, and at the backup while it is activated in home's place (§7.1).
        let home = RfedBackup.shared.holdsHomeLists(node)
        guard let first = after(node: node, home: home, hello: hello) else { return }
        let slow = RfedLink.shared.holdsNoLink(nodeHex: node)
        print("[RfedHello] \(node.prefix(8))\(home ? (RfedBackup.shared.isBackup(node) ? " (backup, in use)" : " (home)") : ""): \(first.summary)")

        // 1. The Distro: its registration and announce (§5.1, §5.2), then
        //    its queue (§5.4), before any channel.
        let listed = Dictionary((hello["distros"] as? [[Any]] ?? []).compactMap { row -> (String, Bool)? in
            guard row.count == 2, let hex = row[0] as? String else { return nil }
            return (hex.lowercased(), row[1] as? Bool ?? false)
        }, uniquingKeysWith: { a, _ in a })
        await RfedDistroClient.shared.atHello(node: node, listed: listed, unregister: first.unregisterDistros)
        if first.pullDistros {
            let pulled = await RfedDistroClient.shared.pull()
            await RfedDistroClient.ingested()
            print("[RfedHello] \(node.prefix(8)): \(pulled) Distro message(s) pulled")
        }

        // 2. The relays (§6.2).
        await RfedNotifyRegistrar.shared.atHello(node: node, register: first.registerRelays,
                                                 unregister: first.unregisterRelays)

        // 3. LXMF, held for the Device Address at the home node (§8).
        if home, first.fetchLxmf, let repository {
            _ = await repository.syncPropagationNode()
        }

        // 4. The channels, reckoned now: the Distro's queue may have changed them.
        guard let channels, let now = after(node: node, home: home, hello: hello) else { return }
        for channel in now.unsubscribe {
            _ = await channels.unsubscribeListed(channelHex: channel, nodeHex: node)
        }
        for (channel, wake) in now.subscribe {
            _ = await channels.subscribeListed(channelHex: channel, wake: wake, nodeHex: node)
        }
        for channel in now.pullChannels {
            guard !slow || UserPreferences.shared.isChannelPushEnabled(channel) else { continue }
            await channels.pullListed(channelHex: channel)
        }
    }

    /// The differences between this device's registrations at `node` and
    /// the hello's lists (app-links rfed_app::after_hello).
    private func after(node: String, home: Bool, hello: [String: Any]) -> After? {
        let own: [String: Any] = [
            "channels": channels?.registrations(nodeHex: node) ?? [],
            "distros": home ? (DistroManager.shared.deliveryHashHex.map { [$0.lowercased()] } ?? []) : [],
            "relays": home ? RfedNotifyRegistrar.shared.relays() : [],
        ]
        guard let differences = RfedProtocol.afterHello(own: own, hello: hello) else {
            print("[RfedHello] \(node.prefix(8)): the differences could not be reckoned")
            return nil
        }
        return After(differences)
    }

    // MARK: - At the backup node, and at a node given up (RfedBackup)

    /// The Distro Addresses the hello's list 2 gives, with "the node holds
    /// this Distro's announce".
    private func listedDistros(_ hello: [String: Any]) -> [String: Bool] {
        Dictionary((hello["distros"] as? [[Any]] ?? []).compactMap { row -> (String, Bool)? in
            guard row.count == 2, let hex = row[0] as? String else { return nil }
            return (hex.lowercased(), row[1] as? Bool ?? false)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// The backup node brought in step with this device's registrations at
    /// home (RFed-spec-next RFed.md §7.3): the differences its hello's answer
    /// shows, in James's order (the Distro and its announce by §5.2's rules,
    /// the relays, the channels with their wake flags), and nothing pulled.
    /// True when each one was taken.
    func bringInStep(node: String, hello: [String: Any]) async -> Bool {
        guard let first = after(node: node, home: true, hello: hello) else { return false }
        print("[RfedHello] \(node.prefix(8)) (backup): \(first.summary); nothing pulled")
        var ok = await RfedDistroClient.shared.atHello(node: node, listed: listedDistros(hello),
                                                         unregister: first.unregisterDistros)
        ok = await RfedNotifyRegistrar.shared.atHello(node: node, register: first.registerRelays,
                                                      unregister: first.unregisterRelays) && ok
        guard let channels else { return false }
        for channel in first.unsubscribe {
            ok = await channels.unsubscribeListed(channelHex: channel, nodeHex: node) && ok
        }
        for (channel, wake) in first.subscribe {
            ok = await channels.subscribeListed(channelHex: channel, wake: wake, nodeHex: node) && ok
        }
        return ok
    }

    /// What the hello's answer at `node` lists as waiting (§3.2, list 4),
    /// pulled there, the Distro's queue first: the backup's when home is
    /// back, a node's given up before its `/forget` (§7.3). No differences
    /// are sent, and no LXMF is fetched.
    func pullWaiting(node: String, hello: [String: Any]) async {
        guard let first = after(node: node, home: true, hello: hello) else { return }
        print("[RfedHello] \(node.prefix(8)): pull what waits\(first.pullDistros ? ", the Distros" : ""), \(first.pullChannels.count) channel(s)")
        if first.pullDistros {
            let pulled = await RfedDistroClient.shared.pull(nodeHex: node)
            await RfedDistroClient.ingested()
            print("[RfedHello] \(node.prefix(8)): \(pulled) Distro message(s) pulled")
        }
        guard let channels else { return }
        for channel in first.pullChannels {
            await channels.pullListed(channelHex: channel, nodeHex: node)
        }
    }

    /// This device's registrations as the backup node is to hold them: its
    /// channels at home (and any at the backup itself), the Distro, the relays.
    func ownLists(backup: String) -> RfedBackupLists {
        RfedBackupLists(channelRows: channels?.registrations(nodeHex: backup) ?? [],
                        distros: DistroManager.shared.deliveryHashHex.map { [$0] } ?? [],
                        relayRows: RfedNotifyRegistrar.shared.relays())
    }

    /// What a device sends after a hello, as app-links reckons it.
    struct After {
        var subscribe: [(String, Bool)] = []
        var unsubscribe: [String] = []
        var registerDistros: [String] = []
        var unregisterDistros: [String] = []
        var announceDistros: [String] = []
        var registerRelays: [(String, String?)] = []
        var unregisterRelays: [(String, String?)] = []
        var pullChannels: [String] = []
        var pullDistros = false
        var fetchLxmf = false

        init(_ o: [String: Any]) {
            subscribe = (o["subscribe"] as? [[Any]] ?? []).compactMap { row in
                guard row.count == 2, let hex = row[0] as? String else { return nil }
                return (hex, row[1] as? Bool ?? false)
            }
            unsubscribe = o["unsubscribe"] as? [String] ?? []
            registerDistros = o["register_distros"] as? [String] ?? []
            unregisterDistros = o["unregister_distros"] as? [String] ?? []
            announceDistros = o["announce_distros"] as? [String] ?? []
            let relays = { (key: String) -> [(String, String?)] in
                (o[key] as? [[Any]] ?? []).compactMap { row in
                    guard row.count == 2, let wake = row[0] as? String else { return nil }
                    return (wake, row[1] as? String)
                }
            }
            registerRelays = relays("register_relays")
            unregisterRelays = relays("unregister_relays")
            pullChannels = o["pull_channels"] as? [String] ?? []
            pullDistros = o["pull_distros"] as? Bool ?? false
            fetchLxmf = o["fetch_lxmf"] as? Bool ?? false
        }

        var summary: String {
            "subscribe \(subscribe.count), unsubscribe \(unsubscribe.count), Distro register \(registerDistros.count)"
                + "/unregister \(unregisterDistros.count)/announce \(announceDistros.count), relays +\(registerRelays.count)"
                + "/-\(unregisterRelays.count), pull \(pullChannels.count) channel(s)\(pullDistros ? ", the Distros" : "")"
                + "\(fetchLxmf ? ", LXMF" : "")"
        }
    }
}
