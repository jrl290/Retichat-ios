// PullDecoderAndLinkTests.swift
//
// Self-contained Swift test script — no XCTest target required.
// Run with:
//
//     swift Retichat-ios/tests/PullDecoderAndLinkTests.swift
//
// Exits with status 0 on success, 1 on any failure.
//
// What it covers
// ──────────────
// These are the iOS-side regression tests for the bug fixes that produced
// the current PULL paging + link-management behaviour:
//
//   1. Reachability-generation primitive: a monotonic Int that bumps only on the
//      transition INTO `.connected`.  Stays put while `.connected` is held.
//      Bumps again on every fresh re-establishment.  Wraps with `&+=` so a
//      decade of reconnects doesn't trap.
//
//   2. Refcounted retain/release pattern for the link-status monitor: the
//      timer is started on the first retain and cancelled only on the LAST
//      release.  Two surfaces (Settings + channel chat) must be able to
//      observe concurrently without one cancelling the other.
//
//   3. Channel-stream filter policy: the persistent `rfed.channel.stream`
//      link keeps a runtime-only filter set of channels whose conversation
//      screen has been opened in this process. Subscribed-but-never-opened
//      channels do not stream live, and opened channels remain in the set
//      until process teardown or unsubscribe.
//
//   4. App-link request ownership policy: only the live RFed stream endpoints
//      use held persistent links. Channel backlog pull stays on the ephemeral
//      path and uses a one-shot raw request after AppLinks reports readiness.
//
//   5. Source-level hooks: channel backlog pull must go on rfed.link as
//      `/channel/pull` with the channel (app-links' request), read as a page,
//      and the channel conversation must trigger that pull again on app
//      foreground.

import Foundation

// ── Test harness ─────────────────────────────────────────────────────────────

var failures: [String] = []

func check(_ cond: @autoclosure () -> Bool, _ name: String, _ detail: String = "") {
    if cond() {
        print("ok    - \(name)")
    } else {
        let msg = detail.isEmpty ? name : "\(name) — \(detail)"
        print("FAIL  - \(msg)")
        failures.append(msg)
    }
}

func sourceFile(_ components: [String]) throws -> String {
    let sourceURL = components.reduce(
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    ) { partial, component in
        partial.appendingPathComponent(component)
    }
    return try String(contentsOf: sourceURL, encoding: .utf8)
}

func sourceFragment(_ source: String, start: String, end: String) -> String? {
    guard let startRange = source.range(of: start) else { return nil }
    guard let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex) else {
        return nil
    }
    return String(source[startRange.lowerBound..<endRange.lowerBound])
}

// ── Reachability generation + refcounted monitor (mirror RfedChannelClient logic) ──

enum NodeStatus { case unknown, unreachable, connected }

/// Pure-logic stand-in for RfedChannelClient's reachability state machine.
/// No timers, no Combine — just the deterministic transitions we need to
/// pin down with tests.
final class LinkMonitorModel {
    private(set) var status: NodeStatus = .unknown
    private(set) var generation: Int = 0

    /// Refcount: how many surfaces want live monitoring.
    private(set) var retainCount: Int = 0
    /// True when the (notional) timer is running.
    private(set) var timerRunning: Bool = false

    func retain() {
        retainCount += 1
        if retainCount == 1 { timerRunning = true }
    }
    func release() {
        guard retainCount > 0 else { return }
        retainCount -= 1
        if retainCount == 0 { timerRunning = false }
    }

    /// Mirror of `refreshRfedNodeStatus` in production.
    func apply(rawReachabilityStatus: Int) {
        let next: NodeStatus
        switch rawReachabilityStatus {
        case 3:  next = .connected
        case 4:  next = .unreachable
        default: next = .unknown
        }
        let wasConnected = status == .connected
        status = next
        if next == .connected && !wasConnected {
            generation &+= 1
        }
    }
}

func testGenerationStartsAtZero() {
    let m = LinkMonitorModel()
    check(m.generation == 0, "rfedReachabilityGeneration starts at 0")
}

func testGenerationBumpsOnEstablishment() {
    let m = LinkMonitorModel()
    m.apply(rawReachabilityStatus: 3) // reachable
    check(m.generation == 1, "first .connected bumps generation to 1")
}

func testGenerationDoesNotBumpWhileHeldConnected() {
    let m = LinkMonitorModel()
    m.apply(rawReachabilityStatus: 3)
    m.apply(rawReachabilityStatus: 3)
    m.apply(rawReachabilityStatus: 3)
    check(m.generation == 1,
          "polling while .connected MUST NOT bump generation")
}

func testGenerationBumpsAgainAfterReestablishment() {
    let m = LinkMonitorModel()
    m.apply(rawReachabilityStatus: 3) // reachable
    m.apply(rawReachabilityStatus: 4) // unreachable
    m.apply(rawReachabilityStatus: 0) // unknown
    m.apply(rawReachabilityStatus: 3) // reachable again
    check(m.generation == 2,
          "fresh .connected after a drop MUST bump generation again")
}

func testGenerationMonotonicAcrossManyCycles() {
    let m = LinkMonitorModel()
    for _ in 0..<10 {
        m.apply(rawReachabilityStatus: 3)
        m.apply(rawReachabilityStatus: 4)
    }
    check(m.generation == 10,
          "ten establish/drop cycles bump generation exactly ten times")
}

func testGenerationIgnoresTransitionsBetweenNonConnected() {
    let m = LinkMonitorModel()
    m.apply(rawReachabilityStatus: 0) // no config / unknown
    m.apply(rawReachabilityStatus: 1) // legacy non-reachable value
    m.apply(rawReachabilityStatus: 2) // legacy non-reachable value
    m.apply(rawReachabilityStatus: 4) // unreachable
    check(m.generation == 0,
          "no .connected transition → no generation bump")
}

func testRetainStartsTimerOnceForMultipleRetains() {
    let m = LinkMonitorModel()
    m.retain()
    check(m.timerRunning, "first retain starts the monitor")
    m.retain()
    check(m.timerRunning && m.retainCount == 2,
          "second retain keeps monitor running, retainCount=2")
}

func testReleaseStopsTimerOnlyOnFinalRelease() {
    let m = LinkMonitorModel()
    m.retain()
    m.retain()
    m.release()
    check(m.timerRunning, "intermediate release MUST NOT stop the monitor")
    m.release()
    check(!m.timerRunning && m.retainCount == 0,
          "final release stops the monitor and zeros the count")
}

func testReleaseIsClampedAtZero() {
    // Spurious release MUST NOT take retainCount negative or thrash the timer.
    let m = LinkMonitorModel()
    m.release()
    m.release()
    check(m.retainCount == 0 && !m.timerRunning,
          "release with no outstanding retain is a no-op")
}

func testSettingsAndChannelChatCoexist() {
    // Reproduces the lifecycle conflict that the refcount fix addressed:
    // SettingsView and a channel chat both want live status; whichever
    // disappears first MUST NOT cancel the other one's monitor.
    let m = LinkMonitorModel()
    m.retain()                // SettingsView appears
    m.retain()                // Channel chat appears
    m.release()               // SettingsView disappears first
    check(m.timerRunning,
          "monitor still running while channel chat retains it")
    m.release()               // Channel chat disappears
    check(!m.timerRunning, "monitor stops once the last surface releases")
}

// ── Channel-stream filter policy (mirror RfedChannelClient logic) ──────────

struct StreamedChannel {
    let id: String
    let nodeId: String
    let isSubscribed: Bool
}

final class ChannelStreamPolicyModel {
    private(set) var openedChannelIds: Set<String> = []

    func markChannelOpened(_ channelId: String) {
        openedChannelIds.insert(channelId.lowercased())
    }

    func removeChannel(_ channelId: String) {
        openedChannelIds.remove(channelId.lowercased())
    }

    func filtersByNode(channels: [StreamedChannel]) -> [String: [String]] {
        let subscribed = channels.filter { $0.isSubscribed }
        let nodes = Set(subscribed.map { $0.nodeId.lowercased() })
        let openedByNode = Dictionary(grouping: subscribed.filter {
            openedChannelIds.contains($0.id.lowercased())
        }) {
            $0.nodeId.lowercased()
        }

        var result: [String: [String]] = [:]
        for node in nodes {
            result[node] = openedByNode[node, default: []].map { $0.id.lowercased() }
        }
        return result
    }
}

func testSubscribedChannelsStartWithEmptyLiveFilters() {
    let model = ChannelStreamPolicyModel()
    let filters = model.filtersByNode(channels: [
        StreamedChannel(id: "aa", nodeId: "node1", isSubscribed: true),
        StreamedChannel(id: "bb", nodeId: "node1", isSubscribed: true)
    ])
    check(filters["node1"] == [],
          "subscribed-but-never-opened channels MUST NOT stream live")
}

func testOpeningChannelAddsOnlyThatChannelToLiveFilters() {
    let model = ChannelStreamPolicyModel()
    model.markChannelOpened("aa")
    let filters = model.filtersByNode(channels: [
        StreamedChannel(id: "aa", nodeId: "node1", isSubscribed: true),
        StreamedChannel(id: "bb", nodeId: "node1", isSubscribed: true)
    ])
    check(filters["node1"] == ["aa"],
          "opening one channel streams only that channel")
}

func testOpenedChannelsStayStreamedAcrossLaterOpens() {
    let model = ChannelStreamPolicyModel()
    model.markChannelOpened("aa")
    model.markChannelOpened("bb")
    let filters = model.filtersByNode(channels: [
        StreamedChannel(id: "aa", nodeId: "node1", isSubscribed: true),
        StreamedChannel(id: "bb", nodeId: "node1", isSubscribed: true),
        StreamedChannel(id: "cc", nodeId: "node1", isSubscribed: true)
    ])
    check(filters["node1"] == ["aa", "bb"],
          "later opens extend the live filter set without dropping earlier opens")
}

func testUnsubscribeDropsChannelFromRuntimeLiveFilters() {
    let model = ChannelStreamPolicyModel()
    model.markChannelOpened("aa")
    model.removeChannel("aa")
    let filters = model.filtersByNode(channels: [
        StreamedChannel(id: "aa", nodeId: "node1", isSubscribed: true)
    ])
    check(filters["node1"] == [],
          "unsubscribed channel MUST be removed from the runtime live filter set")
}

// ── App-link request ownership policy (mirror ConnectionStateManager logic) ──

enum RequestOpenMode: Equatable {
    case none
    case ephemeral
    case persistent
}

struct AppLinkRequestModel {
    static func prefersPersistent(app: String, aspects: [String]) -> Bool {
        let normalizedApp = app.trimmingCharacters(in: .whitespacesAndNewlines)
        var segments = aspects
        if segments.first == normalizedApp {
            segments.removeFirst()
        }
        return normalizedApp == "rfed" && segments == ["link"]
    }

    static func requestOpenMode(usePersistentLink: Bool, currentStatus: Int) -> RequestOpenMode {
        if usePersistentLink { return .persistent }
        if currentStatus != 3 { return .ephemeral }
        return .none
    }
}

func testLiveStreamsPreferPersistentAppLinks() {
    // Since 2026-10-18 every RFed operation and both pushes go on one held
    // rfed.link (RFed-spec Link.md; RfedLink.swift).
    check(
        AppLinkRequestModel.prefersPersistent(app: "rfed", aspects: ["link"]),
        "rfed.link MUST prefer persistent AppLinks"
    )
    check(
        !AppLinkRequestModel.prefersPersistent(app: "rfed", aspects: ["channel", "stream"]),
        "the retired rfed.channel.stream is not held"
    )
    check(
        !AppLinkRequestModel.prefersPersistent(app: "apns", aspects: ["register"]),
        "apns.register stays on the ephemeral AppLinks path"
    )
    let csm = (try? String(contentsOfFile: "Retichat-ios/Retichat/Services/ConnectionStateManager.swift", encoding: .utf8)) ?? ""
    check(csm.contains("return normalizedApp == \"rfed\" && segments == [\"link\"]"),
          "the model above mirrors ConnectionStateManager.prefersPersistentAppLink")
}

func testPersistentRequestStillUpgradesReadyOnlyActiveToHeldLink() {
    check(
        AppLinkRequestModel.requestOpenMode(usePersistentLink: true, currentStatus: 3) == .persistent,
        "persistent request helper MUST call openPersistent even when status is already ACTIVE"
    )
}

func testEphemeralActiveRequestDoesNotReopen() {
    check(
        AppLinkRequestModel.requestOpenMode(usePersistentLink: false, currentStatus: 3) == .none,
        "ephemeral active request MUST reuse the ready app-link state without reopening"
    )
}

func testEphemeralInactiveRequestOpensEphemeralLink() {
    check(
        AppLinkRequestModel.requestOpenMode(usePersistentLink: false, currentStatus: 1) == .ephemeral,
        "ephemeral inactive request MUST open the non-persistent app-link path"
    )
}

func testChannelPullSourceUsesSplitDestinationAndAddressedPayload() {
    do {
        let source = try sourceFile(["Retichat", "Services", "RfedChannelClient.swift"])
        guard let fragment = sourceFragment(
            source,
            start: "func pullDeferred(channel: Channel) async -> Bool {",
            end: "    // MARK: - Live channel stream receive"
        ) else {
            check(false, "extracts pullDeferred source fragment")
            return
        }

        check(
            fragment.contains("RfedLink.shared.request(nodeHex: nodeKey, path: \"/channel/pull\""),
            "channel pull goes on rfed.link as /channel/pull"
        )
        // RFed-spec-next RFed.md §4.4 (6f0ebd3): the request is app-links'
        // channel (a bin), answered by a page [true, [post, ...], more].
        check(
            fragment.contains("RfedProtocol.request([\"path\": \"/channel/pull\", \"channel\": RfedProtocol.hex(channelHashData)])"),
            "channel pull sends the channel"
        )
        check(
            fragment.contains("guard let page = RfedProtocol.page(\"/channel/pull\", response) else {")
                && fragment.contains("self.canPullMore[channelKey] = page.more")
                && fragment.contains("return page.more"),
            "the answer is read as a page, whose `more` says whether to offer another"
        )
        check(
            !fragment.contains("aspects: [\"delivery\"]"),
            "channel pull no longer targets the legacy delivery destination"
        )
    } catch {
        check(false, "reads RfedChannelClient source", String(describing: error))
    }
}

func testConversationSourcePullsChannelOnForeground() {
    do {
        let source = try sourceFile(["Retichat", "Views", "Conversation", "ConversationView.swift"])

        check(
            source.contains("@Environment(\\.scenePhase) private var scenePhase"),
            "conversation view watches scenePhase for foreground pulls"
        )

        guard let fragment = sourceFragment(
            source,
            start: ".onChange(of: scenePhase)",
            end: ".onReceive(Timer.publish"
        ) else {
            check(false, "extracts scenePhase foreground source fragment")
            return
        }

        // Since 2026-10-19 (8faf945) app active is another entry: it counts
        // one, and the entry's steps and its auto-pull (once the rfed link is
        // up) run again, as on opening the channel (ChannelResumeEntryTests).
        check(
            fragment.contains("channelEntries &+= 1") && fragment.contains("lastAutoPullGeneration = nil"),
            "app active counts an entry to the channel on screen"
        )
        let entry = sourceFragment(source, start: ".onChange(of: channelEntries)", end: "}") ?? ""
        check(
            entry.contains("channelClient.canPullMore[channelKey] = nil"),
            "foreground channel pull re-enables the paging affordance before requesting"
        )
        check(
            source.contains(".task(id: \"\\(channelClient.rfedLinkGeneration)/\\(channelEntries)\")")
                && source.contains("Task { await channelClient.pullDeferred(channel: channel) }"),
            "foreground channel pull requests channel backlog on app active"
        )
    } catch {
        check(false, "reads ConversationView source", String(describing: error))
    }
}

// ── Early startup + queued RFed ops (mirror RfedChannelClient logic) ─────

enum ChannelClientStartAction: Equatable {
    case loadPersistedState
    case startNetworkFlows
}

final class ChannelClientStartModel {
    var didLoadPersistedState = false
    var didStartNetworkFlows = false
    var identityReady = false

    func start() -> [ChannelClientStartAction] {
        var actions: [ChannelClientStartAction] = []
        if !didLoadPersistedState {
            didLoadPersistedState = true
            actions.append(.loadPersistedState)
        }
        guard identityReady else { return actions }
        if !didStartNetworkFlows {
            didStartNetworkFlows = true
            actions.append(.startNetworkFlows)
        }
        return actions
    }
}

enum QueuedChannelOperation: Equatable {
    case send(channelId: String)
    case pull(channelId: String)
}

final class PendingRfedOpModel {
    var identityReady = false
    var ownHashReady = false
    private(set) var queued: [QueuedChannelOperation] = []
    private var queuedPullIds: Set<String> = []

    private var canIssueRfedOperations: Bool {
        identityReady && ownHashReady
    }

    func send(channelId: String) -> [QueuedChannelOperation] {
        guard canIssueRfedOperations else {
            queued.append(.send(channelId: channelId.lowercased()))
            return []
        }
        return [.send(channelId: channelId.lowercased())]
    }

    func pull(channelId: String) -> [QueuedChannelOperation] {
        let normalized = channelId.lowercased()
        guard canIssueRfedOperations else {
            if queuedPullIds.insert(normalized).inserted {
                queued.append(.pull(channelId: normalized))
            }
            return []
        }
        return [.pull(channelId: normalized)]
    }

    func drainIfReady() -> [QueuedChannelOperation] {
        guard canIssueRfedOperations else { return [] }
        let drained = queued
        queued = []
        queuedPullIds = []
        return drained
    }
}

func testPersistedStateLoadsBeforeIdentityReady() {
    let model = ChannelClientStartModel()
    check(model.start() == [.loadPersistedState],
          "channel state MUST hydrate before the RFed identity is ready")
    model.identityReady = true
    check(model.start() == [.startNetworkFlows],
          "network flows start later, once identity becomes ready")
}

func testQueuedRfedOpsDrainInOriginalOrderOnceReady() {
    let model = PendingRfedOpModel()
    _ = model.send(channelId: "aa")
    _ = model.pull(channelId: "bb")
    model.identityReady = true
    model.ownHashReady = true
    check(model.drainIfReady() == [
        .send(channelId: "aa"),
        .pull(channelId: "bb")
    ], "queued RFed send/pull requests MUST drain in FIFO order once ready")
}

func testQueuedPullCollapsesDuplicateRequestsUntilReady() {
    let model = PendingRfedOpModel()
    _ = model.pull(channelId: "aa")
    _ = model.pull(channelId: "AA")
    check(model.queued == [.pull(channelId: "aa")],
          "duplicate queued pulls for the same channel MUST collapse before readiness")
}

// ── Verified channel-message delivery state (mirror RfedChannelClient) ─────

func verifiedChannelMessageDeliveryState(isOutgoing: Bool) -> Int {
    isOutgoing ? 1 : 2
}

func testOutgoingVerifiedChannelMessageStaysSingleCheck() {
    check(verifiedChannelMessageDeliveryState(isOutgoing: true) == 1,
          "outgoing echoed channel messages MUST stay at sent, not delivered")
}

func testIncomingVerifiedChannelMessageShowsDelivered() {
    check(verifiedChannelMessageDeliveryState(isOutgoing: false) == 2,
          "incoming channel messages still render as delivered")
}

// ── Run all ─────────────────────────────────────────────────────────────────

print("─── Reachability-generation + refcount tests ───────")
testGenerationStartsAtZero()
testGenerationBumpsOnEstablishment()
testGenerationDoesNotBumpWhileHeldConnected()
testGenerationBumpsAgainAfterReestablishment()
testGenerationMonotonicAcrossManyCycles()
testGenerationIgnoresTransitionsBetweenNonConnected()
testRetainStartsTimerOnceForMultipleRetains()
testReleaseStopsTimerOnlyOnFinalRelease()
testReleaseIsClampedAtZero()
testSettingsAndChannelChatCoexist()

print("─── Channel-stream policy tests ─────────────────────")
testSubscribedChannelsStartWithEmptyLiveFilters()
testOpeningChannelAddsOnlyThatChannelToLiveFilters()
testOpenedChannelsStayStreamedAcrossLaterOpens()
testUnsubscribeDropsChannelFromRuntimeLiveFilters()

print("─── App-link request policy tests ───────────────────")
testLiveStreamsPreferPersistentAppLinks()
testPersistentRequestStillUpgradesReadyOnlyActiveToHeldLink()
testEphemeralActiveRequestDoesNotReopen()
testEphemeralInactiveRequestOpensEphemeralLink()
testChannelPullSourceUsesSplitDestinationAndAddressedPayload()
testConversationSourcePullsChannelOnForeground()

print("─── Early startup + queued RFed op tests ────────────")
testPersistedStateLoadsBeforeIdentityReady()
testQueuedRfedOpsDrainInOriginalOrderOnceReady()
testQueuedPullCollapsesDuplicateRequestsUntilReady()

print("─── Channel delivery-state tests ─────────────────────")
testOutgoingVerifiedChannelMessageStaysSingleCheck()
testIncomingVerifiedChannelMessageShowsDelivered()

print("────────────────────────────────────────────────────")
if failures.isEmpty {
    print("ALL PASS")
    exit(0)
} else {
    print("\(failures.count) FAILURE(S):")
    for f in failures { print("  - \(f)") }
    exit(1)
}
