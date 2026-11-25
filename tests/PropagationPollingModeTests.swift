// PropagationPollingModeTests.swift
//
// Self-contained Swift test script.
// Run with:
//
//     swift Retichat-ios/tests/PropagationPollingModeTests.swift
//
// Exits with status 0 on success, 1 on failure.
//
// IMPORTANT: keep `shouldUsePeriodicPropagationPolling` in sync with the
// production helper in `ChatRepository.swift`.

import Foundation

var failures: [String] = []

func check(_ condition: @autoclosure () -> Bool, _ name: String, _ detail: String = "") {
    if condition() {
        print("ok    - \(name)")
    } else {
        let message = detail.isEmpty ? name : "\(name) — \(detail)"
        print("FAIL  - \(message)")
        failures.append(message)
    }
}

func shouldUsePeriodicPropagationPolling(effectivePropHex: String,
                                         derivedPropHex: String,
                                         propagationStreamFallbackRequired: Bool) -> Bool {
    let effective = normalizedPropagationHex(effectivePropHex)
    return !effective.isEmpty || propagationStreamFallbackRequired
}

func shouldUseRfedPropagationStream(effectivePropHex: String,
                                    derivedPropHex: String) -> Bool {
    let effective = normalizedPropagationHex(effectivePropHex)
    let derived = normalizedPropagationHex(derivedPropHex)
    return !effective.isEmpty && effective == derived
}

func normalizedPropagationHex(_ hex: String) -> String {
    hex.trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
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

func testRfedPropagationStreamKeepsPolling() {
    let derived = "0f75ac15424242424242424242424242"
    check(
        shouldUsePeriodicPropagationPolling(
            effectivePropHex: derived,
            derivedPropHex: derived,
            propagationStreamFallbackRequired: false
        ) == true,
        "derived propagation keeps periodic polling"
    )
}

func testRfedPropagationFallbackStillPolls() {
    let derived = "0f75ac15424242424242424242424242"
    check(
        shouldUsePeriodicPropagationPolling(
            effectivePropHex: derived,
            derivedPropHex: derived,
            propagationStreamFallbackRequired: true
        ) == true,
        "derived propagation polls after stream rejection"
    )
}

func testRfedPropagationStillUsesStream() {
    let derived = "0f75ac15424242424242424242424242"
    check(
        shouldUseRfedPropagationStream(
            effectivePropHex: derived,
            derivedPropHex: derived
        ) == true,
        "derived propagation still uses stream mode"
    )
}

func testStandalonePropagationKeepsPolling() {
    check(
        shouldUsePeriodicPropagationPolling(
            effectivePropHex: "813be36e005df166d8b168d16e69e4ab",
            derivedPropHex: "0f75ac15424242424242424242424242",
            propagationStreamFallbackRequired: false
        ) == true,
        "standalone propagation keeps periodic polling"
    )
}

func testStandalonePropagationDisablesRfedStream() {
    check(
        shouldUseRfedPropagationStream(
            effectivePropHex: "813be36e005df166d8b168d16e69e4ab",
            derivedPropHex: "0f75ac15424242424242424242424242"
        ) == false,
        "standalone propagation does not use rfed stream mode"
    )
}

func testWhitespaceAndCaseNormalization() {
    check(
        shouldUsePeriodicPropagationPolling(
            effectivePropHex: "  0F75AC15424242424242424242424242  ",
            derivedPropHex: "0f75ac15424242424242424242424242",
            propagationStreamFallbackRequired: false
        ) == true,
        "polling hash comparison is normalized"
    )
    check(
        shouldUseRfedPropagationStream(
            effectivePropHex: "  0F75AC15424242424242424242424242  ",
            derivedPropHex: "0f75ac15424242424242424242424242"
        ) == true,
        "stream hash comparison is normalized"
    )
}

func testSourceHooksPropagationReadyPolling() {
    do {
        let repository = try sourceFile(["Retichat", "Services", "ChatRepository.swift"])
        let app = try sourceFile(["Retichat", "RetichatApp.swift"])

        check(
            repository.contains("_ = client.setPropagationNode(nodeHash: nodeHash)"),
            "repository sets the propagation node before sync"
        )
        check(
            repository.contains("_ = bridge.transportRequestPath(destHash: nodeHash)"),
            "repository requests the propagation path when identity is unknown"
        )
        check(
            repository.contains("let ok = client.sync(nodeHash: nodeHash)"),
            "repository foreground/background polling uses LXMF sync"
        )

        guard let activeFragment = sourceFragment(app, start: "case .active:", end: "case .background:") else {
            check(false, "extracts app active scenePhase branch")
            return
        }
        check(
            activeFragment.contains("repository.psyncNeededOnForeground = false"),
            "app foreground clears the suspension marker"
        )
        check(
            activeFragment.contains("repository.pollPropagationNode(force: true)"),
            "app foreground always forces propagation pull"
        )
    } catch {
        check(false, "reads propagation polling sources", String(describing: error))
    }
}

/// The start-up sync waits for the RFed node's link and its binding (James,
/// 2026-10-23: "run the start-up propagation sync when the link to the RFed
/// node comes up, after the delivery binding, instead of 1 s after the stack
/// starts"). A second after the start, a Bluetooth relaunch has no RTNode link
/// yet, so that sync reached nothing (staging: three relaunches, no sync).
///
/// Since the move to RFed's version 3 (6f0ebd3) the binding is the hello each
/// new link says (RFed-spec-next RFed.md §3.1, §3.2): the propagation stream
/// open (`sendPropagationStreamOpen`) and its binder are gone, and the sync
/// follows the hello's answer at the home node, when it lists LXMF held for
/// this device, after the Distro and the relays (RfedHello.swift, James's
/// order).
func testStartUpSyncFollowsTheBinding() {
    do {
        let repository = try sourceFile(["Retichat", "Services", "ChatRepository.swift"])
        guard let polling = sourceFragment(repository, start: "private func startPropagationPolling()",
                                           end: "private func syncPropagationNodesToAppGroup()") else {
            check(false, "extracts startPropagationPolling")
            return
        }
        check(polling.contains("_ = client.setPropagationNode(nodeHash: nodeHash)"),
              "the stack's start still gives the router its propagation node")
        check(polling.contains("Timer.scheduledTimer(withTimeInterval: 300, repeats: true)"),
              "the 5-minute sync stays")
        check(!polling.contains("asyncAfter") && !polling.contains("pollPropagationNode()\n        }\n    }"),
              "no sync on a timer after the start")

        let hello = try sourceFile(["Retichat", "Services", "RfedHello.swift"])
        let link = try sourceFile(["Retichat", "Services", "RfedLink.swift"])
        check(!repository.contains("sendPropagationStreamOpen") && !repository.contains("/propagation/stream/open")
                  && !repository.contains("setBinder(owner: \"propagation\""),
              "no propagation stream open, and no binder for it")
        guard let ensure = sourceFragment(link, start: "func ensure(nodeHex: String) -> Data? {", end: "\n    }\n"),
              let answered = sourceFragment(link, start: "private func helloAnswered(node: String, json: String, active: Bool) {", end: "\n    }\n"),
              let run = sourceFragment(hello, start: "private func run(node: String, hello: [String: Any]) async {", end: "\n    }\n") else {
            check(false, "extracts the link's set-up, its hello's answer and the hello's run")
            return
        }
        // Since stage 7 (backup) the hello is RfedBackup's for that node (RfedLink.applyHello).
        check(ensure.contains("applyHello(node: node, dest: dest)")
                  && link.contains("RfedProtocol.setHello(nodeLink: dest, active: hello.active, since: hello.since) { json in"),
              "every new link says the hello, so every new link syncs what waits")
        guard let distroAt = run.range(of: "await RfedDistroClient.shared.atHello("),
              let relaysAt = run.range(of: "await RfedNotifyRegistrar.shared.atHello("),
              let syncAt = run.range(of: "if home, first.fetchLxmf, let repository {\n            _ = await repository.syncPropagationNode()"),
              let channelsAt = run.range(of: "for channel in now.pullChannels {") else {
            check(false, "the hello's answer is followed by a sync")
            return
        }
        check(distroAt.upperBound < relaysAt.lowerBound && relaysAt.upperBound < syncAt.lowerBound
                  && syncAt.upperBound < channelsAt.lowerBound,
              "the sync comes after the Distro and the relays, before the channels")
        check(answered.contains("guard answer[\"ok\"] as? Bool == true else {") && answered.contains("return\n        }\n        hellos[node] = answer\n        helloTaker?(node, answer)"),
              "but not on a hello the node did not accept: the next link's hello runs it")

        // James, 2026-11-05: over a slow route the device holds no link to
        // RFed and is woken instead. A link it doesn't hold is not bound for
        // pushes, so no sync follows it: wakes sync with force, and the
        // casual cadence is six hours.
        // Since 6f0ebd3 nothing is bound for pushes: a link the device
        // doesn't hold says the hello like any other, and its run pulls only
        // the channels with push on, the ones RFed wakes it for.
        check(run.contains("let slow = RfedLink.shared.holdsNoLink(nodeHex: node)")
                  && run.contains("guard !slow || UserPreferences.shared.isChannelPushEnabled(channel) else { continue }"),
              "a link the device doesn't hold pulls only the channels with push on")
        // Staging, 2026-11-05: closed after each request, a run of channel
        // pulls opened a link per pull over LoRa. A run holds it to its end.
        check(link.contains("guard holdsNoLink(nodeHex: nodeHex), runs[Self.normal(nodeHex)] == nil, csm.slowRouteIdle(destHash: dest),"),
              "a link the device doesn't hold closes only when no run holds it and no request waits")
        let held = try sourceFile(["Retichat", "Services", "ConnectionStateManager.swift"])
        check(held.contains("await ops.inOneRun {\n                for entry in owed {"), "the sends owed at an ACTIVE edge are one run")
        let distro = try sourceFile(["Retichat", "Services", "RfedDistroClient.swift"])
        check(distro.contains("await RfedLink.shared.holding(nodeHexes: [rfedNode]) {\n            for round in 1...Self.pullRoundsMax {"),
              "a distro pull's pages are one run")
        // The re-subscribes at start are gone (6f0ebd3): the hello's
        // differences are sent in its run, one run on the node's link.
        check(hello.contains("await RfedLink.shared.holding(nodeHexes: [node]) { await self.run(node: node, hello: hello) }"),
              "the hello's subscriptions and pulls are one run")
        check(repository.contains("? Self.wokenPollInterval : pollMinInterval"),
              "woken over a slow route, the casual sync waits six hours")
        check(repository.contains("private static let wokenPollInterval: TimeInterval = 6 * 60 * 60"),
              "six hours")
        // James, 2026-11-05: "distro and propagation should be first"; over
        // a slow route the 6-hour check and each link the device opens
        // collect in that order, the channels with push on last.
        check(repository.contains("if woken, !force, let collectAll {\n            collectAll(\"the 6-hour check\")"),
              "over a slow route the 6-hour check collects in order")
        // RFed-spec-next RFed.md §8: on the node's rfed.link (the carrier) the sync is held
        // for its three requests; either way it is followed to its end the same way (followSync).
        guard let start = sourceFragment(repository, start: "func syncPropagationNode() async -> Bool {", end: "\n    }\n") else {
            check(false, "extracts the awaited sync")
            return
        }
        check(start.contains("RfedPropagationCarrier.shared.carries(nodeHash)")
                  && start.contains("return await RfedLink.shared.holding(nodeHexes: [rfedNode]) {")
                  && start.contains("return await followSync(client, nodeHash: nodeHash)"),
              "on rfed.link the sync holds the link for its three requests")
        guard let sync = sourceFragment(repository, start: "private func followSync(", end: "\n    }\n") else {
            check(false, "extracts the followed sync")
            return
        }
        check(sync.contains("while slow || Date() < deadline {") && sync.contains("|| RfedLink.destHash(nodeHex: prefs.effectiveRfedNodeIdentityHash)") && sync.contains("if state == Self.propagationComplete { return true }")
                  && sync.contains("if state < 0 || state >= Self.propagationFailed { return false }"),
              "the collection's sync is awaited to its end, with no deadline of ours over a slow route")
        // The link's binders and its collector are gone (6f0ebd3): a device that
        // holds no link collects by the home node's hello, in James's order
        // (RfedCollect), and the hello's run brings the Distro and LXMF before
        // the channels.
        let collect = try sourceFile(["Retichat", "Services", "RfedCollect.swift"])
        check(collect.contains("await RfedHello.shared.collect(nodeHex: node)") && !link.contains("collector"),
              "a device that holds no link collects by the hello, which brings LXMF before the channels")
        // The collection's channels are the hello run's, with push on only
        // over a slow route (checked above): RfedCollect no longer calls
        // RfedChannelClient.pullPushChannels, which has no caller since 6f0ebd3.
        check(!collect.contains("pullPushChannels"), "the collection pulls the channels by the hello's run")
    } catch {
        check(false, "reads ChatRepository source", String(describing: error))
    }
}

testStartUpSyncFollowsTheBinding()
testRfedPropagationStreamKeepsPolling()
testRfedPropagationFallbackStillPolls()
testRfedPropagationStillUsesStream()
testStandalonePropagationKeepsPolling()
testStandalonePropagationDisablesRfedStream()
testWhitespaceAndCaseNormalization()
testSourceHooksPropagationReadyPolling()

if failures.isEmpty {
    print("all propagation polling tests passed")
    exit(0)
} else {
    print("\n\(failures.count) failure(s)")
    exit(1)
}