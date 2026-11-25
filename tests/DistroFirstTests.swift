// DistroFirstTests.swift
//
// The app's start with a distro: the distro's queue first, then the persisted
// channels (DESIGN_PRINCIPLES §5). Found on Android in private staging,
// 2026-10-10: the start re-subscribed a channel the distro had left on another
// device, the pull applied that leave 0.3 s later, and a post fanned out
// between the two reached the device. iOS had the same order:
// RfedChannelClient re-subscribed on rfed.channel reachability while
// RfedDistroClient pulled after its registration, unsynchronised. Also the
// truth rule: no answer is never a refusal, and a pull the stack's stop cuts
// is said as cancelled. A port of Retichat-android's DistroFirstResubscribeTest
// and Retichat-js distro_first.test.mjs.
//
// Since the move to RFed's version 3 (6f0ebd3) the start re-subscribes
// nothing: each node's hello lists what it holds for the device, and the
// hello's run (RfedHello.swift, RFed-spec-next RFed.md §3.2) goes in James's
// order, the Distro first: its registration and announce, its queue pulled
// and every message applied, then the relays, LXMF, and last the channels,
// whose differences are reckoned after the Distro's queue and are all that is
// sent. One run at a time on a node; a hello accepted during a run (a
// restarted stack's) is run after it. The wiring below pins that run.
//
// DistroFirst and DistroCodec.notAYes run for real. Since 6f0ebd3 nothing
// calls DistroFirst.thenResubscribe (the gate the start's re-subscription
// waited on) or DistroCodec.notAYes (RfedProtocol.read says a missing answer
// as "no answer" now): their tests stay only while the helpers do. The wiring
// needs SwiftData, the FFI and the stack, so it is pinned on the source, as the
// other wiring tests here do.
//
// Run from the workspace root with:
//
//   swiftc -parse-as-library -o /private/tmp/claude-501/distro-first \
//     Retichat-ios/Retichat/Services/DistroCodec.swift \
//     Retichat-ios/tests/DistroFirstTests.swift && \
//     /private/tmp/claude-501/distro-first

import Foundation

nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var checks = 0

func check(_ ok: Bool, _ what: String, line: UInt = #line) {
    checks += 1
    if !ok {
        failures.append(what)
        print("FAIL: \(what) (line \(line))")
    }
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func read(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

/// The text from `from` to the next `to` after it ("" and a failed check when either is missing).
func body(_ text: String, _ from: String, _ to: String) -> String {
    guard let start = text.range(of: from) else { check(false, "found: \(from)"); return "" }
    guard let end = text.range(of: to, range: start.upperBound..<text.endIndex) else { check(false, "found after it: \(to)"); return "" }
    return String(text[start.lowerBound..<end.lowerBound])
}

/// `a` appears, and before `b`.
func before(_ text: String, _ a: String, _ b: String) -> Bool {
    guard let ra = text.range(of: a), let rb = text.range(of: b) else { return false }
    return ra.lowerBound < rb.lowerBound
}

/// A device with persisted channels; RFed's queue holds a sibling's leave of #b.
@MainActor
final class Device {
    var channels: [String]
    var wire: [String] = []
    var said: [(String, Bool)] = []

    init(_ channels: [String]) { self.channels = channels }

    func pullApplyingLeaveOfB() async -> DistroFirst.PullOutcome {
        wire.append("/rfed/pull")
        if let i = channels.firstIndex(of: "b") {
            channels.remove(at: i)
            wire.append("/rfed/unsubscribe #b")
        }
        return .init(blobs: 1, unfinished: nil, morePending: false)
    }

    @discardableResult
    func start(hasDistro: Bool, stopped: () -> Bool = { false }, pull: () async -> DistroFirst.PullOutcome) async -> Bool {
        await DistroFirst.thenResubscribe(hasDistro: hasDistro, pull: pull, stopped: stopped,
                                          say: { line, warning in self.said.append((line, warning)) }) {
            for c in self.channels { self.wire.append("/rfed/subscribe #\(c)") }
        }
    }
}

let later = "a sibling's leave still queued at RFed, if any, is applied when a later pull brings it"

@main
enum DistroFirstTests {
    @MainActor
    static func main() async {
        // The order: the leave the pull applies, then the channels that are left.
        do {
            let d = Device(["a", "b"])
            await d.start(hasDistro: true) { await d.pullApplyingLeaveOfB() }
            check(d.wire == ["/rfed/pull", "/rfed/unsubscribe #b", "/rfed/subscribe #a"],
                  "the leave is applied before any channel is subscribed again, and the left one is not: \(d.wire)")
            check(d.said.count == 1 && d.said[0].0 == "Distro queue pulled and applied first (1 blob(s)): persisted channels may be re-subscribed now"
                  && d.said[0].1 == false, "the applied pull is said: \(d.said)")
        }
        // No distro: at once, no pull.
        do {
            let d = Device(["a", "b"])
            var pulled = false
            await d.start(hasDistro: false) { pulled = true; return .init(blobs: 0, unfinished: nil, morePending: false) }
            check(!pulled && d.wire == ["/rfed/subscribe #a", "/rfed/subscribe #b"] && d.said.isEmpty, "no distro: no pull, no wait")
        }
        // No answer (no interface): the outcome is known, the channels go, and it is said.
        do {
            let d = Device(["a"])
            await d.start(hasDistro: true) {
                .init(blobs: 0, unfinished: "no answer from RFed (no link inside 5 s, or the request went unanswered)", morePending: false)
            }
            check(d.wire == ["/rfed/subscribe #a"], "a pull with no answer still lets the re-subscription go")
            check(d.said.count == 1 && d.said[0].1 && d.said[0].0 ==
                  "Distro pull before re-subscribing stopped after 0 blob(s): no answer from RFed (no link inside 5 s, or the request went unanswered); "
                  + "persisted channels may be re-subscribed now; \(later)", "said, as a warning: \(d.said)")
        }
        // A forget or an adopt under it (the stack still running): cancelled, and the
        // re-subscription still is not dropped silently.
        do {
            let d = Device(["a"])
            await d.start(hasDistro: true) {
                .init(blobs: 2, unfinished: "cancelled: the stack stopped or the distro changed while round 1 waited for RFed", morePending: false)
            }
            check(d.wire == ["/rfed/subscribe #a"], "a pull a distro change cancelled still lets the re-subscription go")
            check(d.said.first?.0.hasPrefix("Distro pull before re-subscribing stopped after 2 blob(s): cancelled: the stack stopped") == true,
                  "said as cancelled, never failed")
        }
        // The stack stopped under it (Settings → Apply), review of 67b8a38: this start ends and
        // subscribes nothing on the restarted stack; that stack's start pulls first, then subscribes.
        do {
            var stops: UInt64 = 0
            let d = Device(["a", "b"])
            let first = stops
            let went = await d.start(hasDistro: true, stopped: { stops != first }) {
                stops += 1 // onStackStopped; the round then comes back cancelled
                return .init(blobs: 0, unfinished: "cancelled: the stack stopped or the distro changed while round 1 waited for RFed", morePending: false)
            }
            check(!went && d.wire.isEmpty, "a start whose stack stopped under its pull subscribes nothing: \(d.wire)")
            check(d.said.count == 1 && d.said[0].1 == false && d.said[0].0 ==
                  "Distro pull before re-subscribing ended with the stack stopped under it after 0 blob(s): "
                  + "this start re-subscribes nothing; the restarted stack's start runs its own distro pull before its re-subscription",
                  "said: \(d.said)")
            let second = stops
            let again = await d.start(hasDistro: true, stopped: { stops != second }) { await d.pullApplyingLeaveOfB() }
            check(again && d.wire == ["/rfed/pull", "/rfed/unsubscribe #b", "/rfed/subscribe #a"],
                  "the restarted stack's start applies the leave, then subscribes the rest: \(d.wire)")
        }
        // The round cap.
        do {
            let s = DistroFirst.said(.init(blobs: 24, unfinished: nil, morePending: true))
            check(s.warning && s.line == "Distro pull before re-subscribing applied 24 blob(s) and stopped at its round cap with more pending: "
                  + "persisted channels may be re-subscribed now; the rest is applied when a later pull brings it", "the round cap is said")
        }

        // No answer is never a refusal (the truth rule).
        check(DistroCodec.notAYes("pre-signed announce", nil) == "RFed did not answer the pre-signed announce", "no answer")
        check(DistroCodec.notAYes("pre-signed announce", Data([0xC2])) == "RFed refused the pre-signed announce (it answered false)", "false")
        check(DistroCodec.notAYes("pre-signed announce", Data([0xC0])) == "RFed refused the pre-signed announce (it answered nil)", "nil")
        check(DistroCodec.notAYes("pre-signed announce", Data([0x91, 0xC2])) == "RFed refused the pre-signed announce (it answered 2 byte(s): 91c2)", "other")
        check(DistroCodec.describeAnswer(Data(0..<17)) == "17 byte(s): 000102030405060708090a0b0c0d0e0f…", "long answers are cut")
        check(DistroCodec.notAYes("registration", nil) == "RFed did not answer the registration", "registration")

        // The wiring: the hello's run, the Distro first (6f0ebd3).
        let hello = read("Retichat/Services/RfedHello.swift")
        let run = body(hello, "private func run(node: String, hello: [String: Any]) async {", "    /// The differences between")
        check(before(run, "guard let first = after(node: node, home: home, hello: hello) else { return }",
                     "await RfedDistroClient.shared.atHello(node: node, listed: listed, unregister: first.unregisterDistros)")
              && before(run, "await RfedDistroClient.shared.atHello(", "if first.pullDistros {")
              && before(run, "if first.pullDistros {", "let pulled = await RfedDistroClient.shared.pull()")
              && before(run, "let pulled = await RfedDistroClient.shared.pull()", "await RfedDistroClient.ingested()"),
              "the Distro first: its registration and announce, then its queue, every message of it applied")
        check(before(run, "await RfedDistroClient.ingested()", "await RfedNotifyRegistrar.shared.atHello(")
              && before(run, "await RfedNotifyRegistrar.shared.atHello(", "if home, first.fetchLxmf, let repository {")
              && before(run, "if home, first.fetchLxmf, let repository {", "guard let channels, let now = after(node: node, home: home, hello: hello) else { return }"),
              "then the relays, then LXMF, then the channels (James's order)")
        check(before(run, "guard let channels, let now = after(", "for channel in now.unsubscribe {")
              && before(run, "for channel in now.unsubscribe {", "for (channel, wake) in now.subscribe {")
              && before(run, "for (channel, wake) in now.subscribe {", "for channel in now.pullChannels {")
              && run.contains("_ = await channels.subscribeListed(channelHex: channel, wake: wake, nodeHex: node)"),
              "the channels' differences are reckoned after the Distro's queue, so a sibling's leave is applied before any channel is subscribed again")
        check(hello.contains("\"channels\": channels?.registrations(nodeHex: node) ?? [],"),
              "the channels compared with the hello's list are this device's at that node")
        // Every return is said: an answer that waits, one that cannot be reckoned,
        // a hello the node did not accept.
        check(hello.contains("if !ready { print(\"[RfedHello] \\(node.prefix(8)): the hello's answer waits for the channel list and the stack\") }")
              && hello.contains("private var ready: Bool { channelsLoaded && repository?.lxmfClient != nil }")
              && hello.contains("print(\"[RfedHello] \\(node.prefix(8)): the differences could not be reckoned\")"),
              "a run that waits for the channel list and the stack, or cannot be reckoned, is said")
        let link = read("Retichat/Services/RfedLink.swift")
        check(link.contains("print(\"[RfedLink] \\(node.prefix(8)): hello not accepted (\\(answer[\"reason\"] as? String ?? \"an unreadable answer\"))\")"),
              "a hello the node did not accept is said, not dropped silently")
        // A stop under the start (review of 67b8a38): one run at a time on a
        // node, and a hello accepted during it, a restarted stack's among them,
        // is run after it, so that hello's run pulls the Distro before it
        // reckons the channels. The gate's stop count is gone with the gate.
        check(hello.contains("guard ready, !running.contains(node) else {\n            waiting[node] = answer")
              && hello.contains("while let hello = next {\n                await RfedLink.shared.holding(nodeHexes: [node]) { await self.run(node: node, hello: hello) }\n                next = waiting.removeValue(forKey: node)"),
              "one run at a time on a node; a hello accepted meanwhile is run after it")

        let channel = read("Retichat/Services/RfedChannelClient.swift")
        let startBody = body(channel, "func start() {", "func stop() {")
        check(before(startBody, "RfedHello.shared.attach(channels: self)", "scheduleResubscribeOnRfedChannelActive()"),
              "the hello's runs wait for the channel list, which the start hands over")
        let resub = body(channel, "private func resubscribePersistedChannels()", "/// Hold the link to the node of each subscribed channel")
        check(resub.contains("print(\"[RfedChannel] No persisted channels to re-subscribe at this start\")")
              && resub.contains("reconfigureChannelStreams()") && !resub.contains("/channel/subscribe")
              && !resub.contains("subscribeOnServer("),
              "the start sends nothing per channel: it holds each node's link, whose hello does the rest; no channels is said")
        let hold = body(channel, "private func reconfigureChannelStreams() {", "\n    }\n")
        check(hold.contains("for node in nodes where !RfedLink.shared.holdsNoLink(nodeHex: node) {")
              && hold.contains("RfedLink.shared.ensure(nodeHex: node)"),
              "over a slow route no link is held: the next link opened for a request says the hello, or a wake does")
        check(channel.contains(".map { [Self.normalizedHex($0.id), UserPreferences.shared.isChannelPushEnabled($0.id)] }")
              && !channel.contains("registerForChannel("),
              "the push setting goes with the channel as its wake flag (§4.1), in the hello's differences: no push re-registration")
        let handlers = body(channel, "private func installRfedLinkHandlers() {", "private func loadPersistedMessages()")
        check(handlers.contains("self?.releaseQueuedPosts()") && !handlers.contains("resubscribe"),
              "the channel-queue binder releases the queued posts; nothing is re-subscribed on an ACTIVE edge")
        check(!channel.contains("DistroFirst.thenResubscribe(") && !channel.contains("pullForStart()"),
              "no start gate: the hello's run orders it")

        let distro = read("Retichat/Services/RfedDistroClient.swift")
        let stopped = body(distro, "func onStackStopped() {", "// MARK: - Registration")
        check(before(stopped, "stackStops &+= 1", "epoch &+= 1"), "the stack's stop is counted first")
        // What the NSE pulled is handed to the blob queue at the stack's start,
        // before any hello can come, so the run's barrier covers it too.
        let repo = read("Retichat/Services/ChatRepository.swift")
        check(body(repo, "func importNSEMessages() {", "let messages = PendingNotification.readAndClearNSEMessages()")
                .contains("RfedDistroClient.importNSEBlobs()")
              && body(distro, "nonisolated static func importNSEBlobs() {", "\n    }\n").contains("for blob in blobs { ingestBlob(blob, shownByNSE: true) }")
              && distro.contains("nonisolated static func ingestBlob(_ blob: Data, shownByNSE: Bool = false) {\n        blobQueue.async {"),
              "what the NSE pulled goes on the blob queue the run's barrier waits behind")
        let barrier = body(distro, "nonisolated static func ingested() async {", "/// Rounds are sequential")
        check(barrier.contains("blobQueue.async {") && barrier.contains("Task { @MainActor in done.resume() }"),
              "the barrier queues behind the unwraps and their main-actor hand-offs")
        check(!barrier.contains("sleep") && !barrier.contains("asyncAfter"), "a completion signal, never a wait for time")
        let pullRun = body(distro, "private func runPull(_ k: RegKey, _ dest: Data, at rfedNode: String) async -> DistroFirst.PullOutcome {", "// MARK: - Inbound")
        check(pullRun.contains("unfinished = \"cancelled: the stack stopped or the distro changed while round \\(round) waited for RFed\""),
              "a stop under a round is said as cancelled")
        check(pullRun.contains("unfinished = \"cancelled: the stack stopped or the distro changed before round \\(round)\""), "and before one")
        check(!pullRun.contains("guard isCurrent(k) else { break }"), "a superseded pull never breaks off without a word")
        check(!pullRun.contains("status.lastError = \"RFed pull: link not reachable\"") && !pullRun.contains("): link not reachable\")"),
              "no answer is not called \"link not reachable\"")
        // The truth rule since 6f0ebd3: app-links reads the answer, and a
        // missing one reads as "no answer", never as a refusal.
        let proto = read("Retichat/Services/RfedProtocol.swift")
        check(proto.contains("guard let answer, !answer.isEmpty else { return [\"ok\": false, \"reason\": \"no answer\"] }"),
              "no answer reads as \"no answer\"")
        let announce = body(distro, "private func publishAnnounce(", "func republishAnnounce()")
        check(announce.contains("let said = \"Distro announce: \\(verdict.reason ?? \"no answer\")\"") && announce.contains("print(\"[Distro] \\(said)\")"),
              "the announce says no answer or the refusal with the node's reason")
        check(!announce.contains("status.lastError = \"RFed refused the pre-signed announce\""), "never a refusal for no answer")
        let register = body(distro, "private func register(_ k: RegKey, atHello: Bool, at node: String? = nil) async -> Bool {", "private func publishAnnounce(")
        check(register.contains("fail(k, \"registration: \\(verdict.reason ?? \"no answer\")\")")
              && !register.contains("fail(k, \"RFed link not reachable\")"), "the registration too")

        // An unset hash is the default node: the destinations are unusable only for a set
        // one that is not 32 hex characters, never "no RFed node configured".
        check(distro.contains("private static let noNode = \"the RFed node identity hash set here is not 32 hex characters\"")
              && distro.contains("print(\"[Distro] pull: \\(Self.noNode)\")") && !distro.contains("no RFed node configured"),
              "an unusable node hash is said as what it is")

        // The NSE's twin: a round with no answer, after its path was found, is not "RFed not reachable".
        let nse = read("NotificationService/NSEDistroPull.swift")
        check(nse.contains("NSLog(\"[NSE-Distro] pull round %d: no answer from RFed (%@)\", round, reply[\"reason\"] as? String ?? \"?\")")
              && !nse.contains("NSLog(\"[NSE-Distro] pull round %d: RFed not reachable\", round)"), "the NSE says no answer")
        // The NSE subscribes nothing and registers no channel push: it has no re-subscription to order.
        for file in ["NotificationService/NotificationService.swift", "NotificationService/NSEDistroPull.swift", "NotificationService/NSEChannelPull.swift"] {
            let text = read(file)
            check(!text.isEmpty && !text.contains("/rfed/subscribe") && !text.contains("/channel/subscribe")
                  && !text.contains("registerForChannel("), "\(file) never subscribes a channel")
        }

        // Over a slow route (DESIGN_PRINCIPLES §1, "LoRa connections", 2026-11-13: an iPad on an
        // RNode waited 5 s for RFed and re-subscribed no channel in the whole run): no 5 s wait.
        // Since 6f0ebd3 nothing waits for RFed at a start: a node's hello comes when its link is
        // up, and over a slow route (no link held) its run pulls only the channels with push on.
        check(link.contains("return ConnectionStateManager.shared.appLinkRouteSpeed(destHash: dest) == 2\n            && RfedNotifyRegistrar.shared.hostsMeshRelay"),
              "slow: the route measured slow, with this device hosting its wake address")
        check(run.contains("let slow = RfedLink.shared.holdsNoLink(nodeHex: node)")
              && run.contains("guard !slow || UserPreferences.shared.isChannelPushEnabled(channel) else { continue }"),
              "over a slow route the run pulls only the channels with push on")
        check(!channel.contains("waitForRfedReachable(") && !channel.contains("rfedRouteIsSlow()"),
              "the start waits for RFed no more")

        print("\(checks) checks, \(failures.count) failed")
        if !failures.isEmpty { exit(1) }
    }
}
