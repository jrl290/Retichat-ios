// OwedLxmfFetchTests.swift
//
// The fetch from LXMF that a hello's run owes the node in use while its
// carrier is not set (RFed-spec-next RFed.md §8). The Android check on the
// M5 (2026-11-25): at the switch to the backup, the run after the backup's
// hello fetched before the backup's LXMF terms had come (they are asked for
// only at the switch), so the router's fetch went on a link of its own that
// failed, and nothing fetched again. The fetch is now owed, and goes when the
// carrier is set for that node, the event of its lxmf.propagation announce:
// no timer, no retry, one owed, dropped when it runs or the node in use
// changes.
//
// OwedLxmfFetch lives in Retichat/Services/RfedLink.swift between the
// BEGIN/END OwedLxmfFetch markers (Foundation only); the test lifts that
// block out and runs it. The wiring needs the FFI and the stack, so it is
// asserted on the source. Run from the workspace root with:
//
//   { echo 'import Foundation'; \
//     sed -n '/^\/\/ BEGIN OwedLxmfFetch/,/^\/\/ END OwedLxmfFetch/p' \
//     Retichat-ios/Retichat/Services/RfedLink.swift; } \
//     > /private/tmp/claude-501/OwedLxmfFetch.swift && \
//   swiftc -parse-as-library -o /private/tmp/claude-501/owed-lxmf-fetch \
//     /private/tmp/claude-501/OwedLxmfFetch.swift \
//     Retichat-ios/tests/OwedLxmfFetchTests.swift && \
//     /private/tmp/claude-501/owed-lxmf-fetch
//
// Exits with status 0 on success, 1 on any failure.

import Foundation

nonisolated(unsafe) var failures: [String] = []

func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL"): \(what)")
    if !ok { failures.append(what) }
}

let home = String(repeating: "a", count: 32)
let backupNode = String(repeating: "b", count: 32)

func testTheFetchGoesOnceWhenTheCarrierIsSetForItsNode() {
    var owed = OwedLxmfFetch()
    check(!owed.carrierSet(for: backupNode), "nothing owed: a carrier set runs nothing")
    owed.owe(backupNode)
    check(!owed.carrierSet(for: home), "a carrier set for another node runs nothing")
    check(owed.node == backupNode, "the fetch stays owed to its node")
    check(owed.carrierSet(for: backupNode), "the carrier set for that node: the fetch goes")
    check(!owed.carrierSet(for: backupNode) && owed.node == nil, "once: nothing owed after it")
}

func testOneFetchIsOwed() {
    var owed = OwedLxmfFetch()
    owed.owe(home)
    owed.owe(backupNode)
    check(!owed.carrierSet(for: home) && owed.carrierSet(for: backupNode), "one owed: a later one takes its place")
}

func testItIsDroppedWhenTheNodeInUseChangesOrTheStackStops() {
    var owed = OwedLxmfFetch()
    owed.owe(backupNode)
    owed.nodeInUse(backupNode)
    check(owed.node == backupNode, "the node in use is the same: still owed")
    owed.nodeInUse(home)
    check(owed.node == nil && !owed.carrierSet(for: backupNode), "the node in use changed: dropped")
    owed.owe(home)
    owed.drop()
    check(owed.node == nil, "the stack stopped: dropped")
}

func source(_ path: String) -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

func body(_ text: String, _ start: String, _ end: String = "\n    }\n") -> String {
    guard let from = text.range(of: start) else { return "" }
    let rest = text[from.upperBound...]
    return String(rest[..<(rest.range(of: end)?.lowerBound ?? rest.endIndex)])
}

func before(_ text: String, _ a: String, _ b: String) -> Bool {
    guard let x = text.range(of: a), let y = text.range(of: b) else { return false }
    return x.lowerBound < y.lowerBound
}

func testTheWiring() {
    let repo = source("Retichat/Services/ChatRepository.swift")
    let sync = body(repo, "func syncPropagationNode() async -> Bool {")
    check(before(sync, "if RfedPropagationCarrier.shared.awaitsTerms(nodeHex: inUse) {", "guard let nodeHash = propagationNodeForSync(client) else { return false }")
              && sync.contains("RfedPropagationCarrier.shared.owe(nodeHex: inUse) { [weak self] in")
              && sync.contains("_ = await self?.syncPropagationNode()"),
          "the sync owes the fetch while the node in use's terms are still to be heard, before any link of the router's own")
    check(source("Retichat/Services/RfedHello.swift").contains("if home, first.fetchLxmf, let repository {\n            _ = await repository.syncPropagationNode()"),
          "the hello's run fetches through that sync")
    let link = source("Retichat/Services/RfedLink.swift")
    let awaits = body(link, "func awaitsTerms(nodeHex: String) -> Bool {")
    check(awaits.contains("known.lxmfAsks == nil") && awaits.contains("carried != propagation")
              && awaits.contains("RfedLink.normal(UserPreferences.shared.effectiveLxmfPropagationHash) == propagation"),
          "owed only while no carrier is set and LXMF's terms there are not heard, and the router propagates through that node (no override)")
    let carrierSync = body(link, "func sync(nodeHex: String, client given: LxmfClient? = nil) -> Bool {")
    check(before(carrierSync, "carried = set && cost != nil ? known?.propagation.hexString : nil",
                 "if carried != nil, owed.carrierSet(for: node), let fetch = owedFetch {")
              && carrierSync.contains("owedFetch = nil") && carrierSync.contains("Task { await fetch() }"),
          "the carrier set for that node runs the owed fetch, once")
    check(link.contains("RfedProtocol.onPropagationHeard { node in\n            Task { @MainActor in RfedPropagationCarrier.shared.sync(nodeHex: node) }"),
          "the lxmf.propagation announce is the event that sets the carrier")
    check(!body(link, "func owe(nodeHex: String, _ fetch: @escaping @MainActor () async -> Void) {").contains("asyncAfter")
              && !link.contains("Timer.scheduledTimer"),
          "no timer: the fetch waits for the event")
    check(before(body(repo, "func followNodeInUse() {"), "RfedPropagationCarrier.shared.nodeInUse(prefs.rfedNodeInUse)",
                 "RfedPropagationCarrier.shared.sync(nodeHex: prefs.rfedNodeInUse, client: client)")
              && body(repo, "func stopService() {").contains("RfedPropagationCarrier.shared.stackStopped()"),
          "dropped when the node in use changes, and when the stack stops")
}

/// A propagation node set in Settings has no hello to say that messages wait
/// there. On a network with no RFed node the app fetched from it 5 minutes
/// after its start (an iPad, 2026-12-17).
func testASetNodeIsAskedWhenItsLinkComesUp() {
    let runtime = source("Retichat/Services/DistroOutboxRuntime.swift")
    let deliver = body(runtime, "static func deliver(dest: Data, status: UInt8, linkId: Data?) {")
    check(before(deliver, "if status == RetichatBridge.appLinkActive {", "Task { @MainActor in DistroOutboxRuntime.shared.onPropagationLink?(dest) }")
              && before(deliver, "Task { @MainActor in DistroOutboxRuntime.shared.onPropagationLink?(dest) }", "status == RetichatBridge.appLinkRecovered"),
          "a new link to the propagation node is told")
    check(body(runtime, "private func listen(_ outbox: DistroOutbox, generation mine: Int) {")
              .contains("if let dest = port.linkDest() { onPropagationLink?(dest) }"),
          "a link up before the app listened is told too")
    let repo = source("Retichat/Services/ChatRepository.swift")
    check(body(repo, "private func startPropagationPolling() {").contains("self?.propagationLinkCameUp(dest)"), "the repository hears of it")
    let cameUp = body(repo, "private func propagationLinkCameUp(_ dest: Data) {")
    check(before(cameUp, "guard dest.hexString == UserPreferences.normalizedHex(prefs.rfedLxmfPropOverride) else { return }", "pollPropagationNode(force: true)"),
          "and fetches, only from the node set in Settings: at an RFed node the hello decides")
}

@main
enum OwedLxmfFetchTests {
    static func main() {
        testTheFetchGoesOnceWhenTheCarrierIsSetForItsNode()
        testOneFetchIsOwed()
        testItIsDroppedWhenTheNodeInUseChangesOrTheStackStops()
        testTheWiring()
        testASetNodeIsAskedWhenItsLinkComesUp()
        if failures.isEmpty {
            print("all owed LXMF fetch tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
