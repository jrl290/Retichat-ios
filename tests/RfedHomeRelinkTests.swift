// RfedHomeRelinkTests.swift
//
// A request on home's rfed.link that gets no answer links home again, once
// (James, 2026-11-30: "Yes, fix them"). That day the home node stopped
// answering requests on the links clients already held, while a link opened
// afresh was answered at once; the app kept its link, and every request on it
// went unanswered until it was restarted. Now a request home's link leaves
// unanswered within its own deadline closes that link and links home again,
// on that event, with no timer; the request is not sent again. The link so
// opened is marked: one more with no answer there is handled as before, until
// a request on it other than its hello is answered.
//
// RfedHomeRelink (Retichat/Services/RfedHomeRelink.swift) holds the decision,
// Foundation only. AppLinkRequestOutcome, how the FFI reports a request's end,
// lives in Retichat/Services/LxmfClient.swift between the BEGIN/END
// AppLinkRequestOutcome markers (Foundation only); the test lifts that block
// out and runs it. The wiring needs the FFI and the stack, so it is asserted
// on the source, as the other wiring tests here do. Run from the workspace
// root with:
//
//   { echo 'import Foundation'; \
//     sed -n '/^\/\/ BEGIN AppLinkRequestOutcome/,/^\/\/ END AppLinkRequestOutcome/p' \
//     Retichat-ios/Retichat/Services/LxmfClient.swift; } \
//     > /private/tmp/claude-501/AppLinkRequestOutcome.swift && \
//   swiftc -parse-as-library -o /private/tmp/claude-501/rfed-home-relink \
//     /private/tmp/claude-501/AppLinkRequestOutcome.swift \
//     Retichat-ios/Retichat/Services/RfedHomeRelink.swift \
//     Retichat-ios/tests/RfedHomeRelinkTests.swift && \
//     /private/tmp/claude-501/rfed-home-relink
//
// Exits with status 0 on success, 1 on any failure.

import Foundation

nonisolated(unsafe) var failures: [String] = []

func check(_ condition: @autoclosure () -> Bool, _ name: String, _ detail: String = "") {
    if condition() {
        print("ok    - \(name)")
    } else {
        let message = detail.isEmpty ? name : "\(name) — \(detail)"
        print("FAIL  - \(message)")
        failures.append(message)
    }
}

/// An outcome on home's link while home is the node in use, not judged.
func home(_ relink: inout RfedHomeRelink, _ outcome: RfedHomeRelink.Outcome, sentOn: UInt64) -> RfedHomeRelink.Decision {
    relink.decide(outcome, sentOn: sentOn, homeInUse: true, judging: false)
}

/// RfedLink's part after `.relink`: the close app-links reports as NONE.
func closeForRelink(_ relink: inout RfedHomeRelink) {
    relink.closing(reported: true)
}

func testUnansweredOnHomeRelinksOnce() {
    var relink = RfedHomeRelink()
    let sent = relink.generation
    check(home(&relink, .unanswered, sentOn: sent) == .relink, "a request home's link leaves unanswered: home is linked again")
    check(relink.generation != sent, "the relink starts a new generation of home's link")
    check(relink.marked, "the link the relink opens is marked")
    closeForRelink(&relink)
    check(relink.linkDown(closed: true), "the relink's own close is no link that went down (RfedBackup is not told)")
    check(relink.generation == sent &+ 1 && relink.marked, "its close's event starts no further generation and keeps the mark")
    check(!relink.linkDown(closed: false), "after it, a link that goes down is one")
}

func testUnansweredAgainOnTheRelinkedLinkDoesNotRelink() {
    var relink = RfedHomeRelink()
    _ = home(&relink, .unanswered, sentOn: relink.generation)
    closeForRelink(&relink)
    _ = relink.linkDown(closed: true)
    let onNew = relink.generation
    check(home(&relink, .unanswered, sentOn: onNew) == .nothing(.marked), "no answer on the relinked link either: not linked again")
    check(home(&relink, .unanswered, sentOn: onNew) == .nothing(.marked), "nor on the next: handled as before")
    check(relink.generation == onNew && relink.marked, "the link and its mark stay as they were")
}

func testAnAnswerOnTheRelinkedLinkEndsTheMark() {
    var relink = RfedHomeRelink()
    _ = home(&relink, .unanswered, sentOn: relink.generation)
    closeForRelink(&relink)
    _ = relink.linkDown(closed: true)
    let onNew = relink.generation
    // Its hello never goes through RfedLink.request: only a request's answer counts.
    check(home(&relink, .answered, sentOn: onNew) == .markEnded, "a request answered on the relinked link ends the mark")
    check(!relink.marked, "unmarked")
    check(home(&relink, .answered, sentOn: onNew) == .nothing(.asBefore), "a later answer changes nothing")
    check(home(&relink, .unanswered, sentOn: onNew) == .relink, "then a request with no answer links home again, once")
}

func testTheBackupsLinkWhileItServesIsNeverRelinked() {
    var relink = RfedHomeRelink()
    let before = relink
    let decision = relink.decide(.unanswered, sentOn: relink.generation, homeInUse: false, judging: false)
    check(decision == .nothing(.notHome), "no answer on the backup's link while it serves (or another node's): nothing")
    check(relink == before, "and nothing changes")
}

func testAStaleOutcomeFromAnOldLinkDoesNothing() {
    var relink = RfedHomeRelink()
    let onOld = relink.generation
    check(!relink.linkDown(closed: false), "home's link went down by itself")
    check(home(&relink, .unanswered, sentOn: onOld) == .nothing(.oldLink), "a late 'no answer' from the link that went: nothing")
    check(home(&relink, .answered, sentOn: onOld) == .nothing(.oldLink), "a late answer from it: nothing")
    check(home(&relink, .unanswered, sentOn: relink.generation) == .relink, "one on the link held now still relinks")
}

func testSeveralTimeoutsTogetherRelinkOnce() {
    var relink = RfedHomeRelink()
    let onOld = relink.generation
    let decisions = (0..<4).map { _ in home(&relink, .unanswered, sentOn: onOld) }
    check(decisions.filter { $0 == .relink }.count == 1, "four requests with no answer on one link: one relink",
          "\(decisions)")
    check(decisions.dropFirst().allSatisfy { $0 == .nothing(.oldLink) }, "the others went on the link the relink replaced")
}

/// The rule's decision on home's link for what the FFI reported.
func ffi(_ relink: inout RfedHomeRelink, status: Int32, bytes: [UInt8] = [], sentOn: UInt64) -> RfedHomeRelink.Decision {
    let outcome = bytes.withUnsafeBufferPointer {
        AppLinkRequestOutcome(status: status, bytes: $0.baseAddress, count: UInt32($0.count))
    }
    return home(&relink, RfedHomeRelink.Outcome(outcome), sentOn: sentOn)
}

func testAnswersAndOtherFailuresDoNothing() {
    var relink = RfedHomeRelink()
    let sent = relink.generation
    let before = relink
    // msgpack of {"ok": true} and of {"ok": false, "reason": "stamp_invalid"}: both answers (status 0).
    let accepted: [UInt8] = [0x81, 0xa2, 0x6f, 0x6b, 0xc3]
    let refused: [UInt8] = [0x82, 0xa2, 0x6f, 0x6b, 0xc2, 0xa6, 0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e,
                            0xad, 0x73, 0x74, 0x61, 0x6d, 0x70, 0x5f, 0x69, 0x6e, 0x76, 0x61, 0x6c, 0x69, 0x64]
    check(ffi(&relink, status: 0, bytes: accepted, sentOn: sent) == .nothing(.asBefore), "answered (status 0): nothing")
    check(ffi(&relink, status: 0, bytes: refused, sentOn: sent) == .nothing(.asBefore), "refused, an answer too (status 0): nothing")
    check(ffi(&relink, status: 0, sentOn: sent) == .nothing(.asBefore), "an empty answer (status 0): nothing")
    check(ffi(&relink, status: 2, sentOn: sent) == .nothing(.asBefore),
          "the request's own failure (status 2: app-links tore the link down): nothing")
    check(ffi(&relink, status: 3, sentOn: sent) == .nothing(.asBefore), "not sent (status 3, link not active): nothing")
    check(home(&relink, RfedHomeRelink.Outcome(.notSent), sentOn: sent) == .nothing(.asBefore),
          "no link ACTIVE within the 5 s (appLinkRequest's .notSent): nothing")
    check(relink == before, "and nothing changes")
    check(ffi(&relink, status: 1, sentOn: sent) == .relink, "no answer within the deadline (status 1): home is linked again")
}

func testNotWhileHomesLinkIsJudged() {
    var relink = RfedHomeRelink()
    let sent = relink.generation
    let before = relink
    check(relink.decide(.unanswered, sentOn: sent, homeInUse: true, judging: true) == .nothing(.judging),
          "no answer while RfedBackup judges home's link (a start or a wake): its hello decides")
    check(relink == before, "the link is left to that hello")
    check(home(&relink, .unanswered, sentOn: sent) == .relink, "once judged, a request with no answer relinks")
}

func testTheReplacedLinksEventsBeforeTheCloseIsReported() {
    var relink = RfedHomeRelink()
    _ = home(&relink, .unanswered, sentOn: relink.generation)
    let onNew = relink.generation
    closeForRelink(&relink)
    // The old link failed on its own just before the close: app-links queued
    // its DISCONNECTED ahead of the close's NONE.
    check(relink.linkDown(closed: false), "a DISCONNECTED before the close's NONE is the replaced link's")
    check(relink.generation == onNew && relink.marked, "it starts no generation: the new link keeps its mark")
    check(relink.linkDown(closed: true), "the close's NONE is the relink's own")
    check(!relink.linkDown(closed: false) && relink.generation == onNew &+ 1, "the next one down is a link that went down")
    check(!relink.marked, "and the mark goes with the link it was on")
}

func testAMarkGoesWithItsLink() {
    var relink = RfedHomeRelink()
    _ = home(&relink, .unanswered, sentOn: relink.generation)
    closeForRelink(&relink)
    _ = relink.linkDown(closed: true)
    check(relink.marked, "the relinked link is marked")
    check(!relink.linkDown(closed: false), "it goes down by itself (a request's own failure tore it down)")
    check(!relink.marked, "the link opened next is not the relink's: unmarked")
    check(home(&relink, .unanswered, sentOn: relink.generation) == .relink, "no answer on it relinks once")
}

func testACloseNotReportedLeavesNothingWaiting() {
    var relink = RfedHomeRelink()
    _ = home(&relink, .unanswered, sentOn: relink.generation)
    relink.closing(reported: false)   // app-links held no link: no NONE comes
    check(relink.ownClosesToCome == 0, "nothing waits for a close app-links does not report")
    check(!relink.linkDown(closed: true), "so the next one down is told as before")
}

func testTheStackStopping() {
    var relink = RfedHomeRelink()
    let onOld = relink.generation
    _ = home(&relink, .unanswered, sentOn: onOld)
    closeForRelink(&relink)
    relink.stackStopped()
    check(!relink.marked && relink.ownClosesToCome == 0, "a stop of the stack ends the mark and the close awaited")
    check(home(&relink, .unanswered, sentOn: onOld) == .nothing(.oldLink), "an outcome from the stopped stack's link: nothing")
    check(home(&relink, .unanswered, sentOn: relink.generation) == .relink, "the new stack's link relinks as the rule says")
}

func testTheFFIOutcome() {
    let bytes: [UInt8] = [0x82, 0xa2, 0x6f, 0x6b]
    let answered = bytes.withUnsafeBufferPointer { AppLinkRequestOutcome(status: 0, bytes: $0.baseAddress, count: UInt32($0.count)) }
    check(answered == .answered(Data(bytes)) && answered.answer == Data(bytes), "status 0: the answer, its bytes copied")
    check(AppLinkRequestOutcome(status: 0, bytes: nil, count: 0).answer == nil, "an empty answer reads nil, as before")
    check(AppLinkRequestOutcome(status: 1, bytes: nil, count: 0) == .unanswered, "status 1: no answer within the caller's deadline")
    check(AppLinkRequestOutcome(status: 2, bytes: nil, count: 0) == .failed, "status 2: the request's own failure")
    check(AppLinkRequestOutcome(status: 3, bytes: nil, count: 0) == .notSent, "status 3: not sent (link not active, bad arguments)")
    check(AppLinkRequestOutcome(status: -1, bytes: nil, count: 0) == .notSent, "any other status: not sent")
    check([AppLinkRequestOutcome.unanswered, .failed, .notSent].allSatisfy { $0.answer == nil },
          "every outcome but an answer reads nil, as the request functions returned before")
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
    let link = source("Retichat/Services/RfedLink.swift")
    check(!link.isEmpty, "RfedLink.swift is read")
    let request = body(link, "func request(nodeHex: String, path: String, payload: Data) async -> Data? {")
    check(before(request, "let sentOn = linkGeneration(node)", "await ConnectionStateManager.shared.appLinkRequest(")
              && before(request, "appLinkRequest(", "relinkIfUnanswered(node: node, dest: dest, path: path, outcome: outcome, sentOn: sentOn)")
              && request.contains("return answer"),
          "a request takes its link's generation as it goes, and its outcome to the rule; its caller still has the answer or nil")
    let rule = body(link, "outcome: AppLinkRequestOutcome, sentOn: UInt64) {")
    check(rule.contains("node == home && Self.normal(prefs.rfedNodeInUse) == home"),
          "only home's link while home is the node in use")
    check(rule.contains("let seen = RfedHomeRelink.Outcome(outcome)"), "the FFI's outcome read by the rule")
    check(rule.contains("judging: RfedBackup.shared.judgingHome"), "not while RfedBackup judges home's link")
    check(before(rule, ".closing(reported: csm.appLinkStatus(destHash: dest) != 0)", "csm.closeAppLink(destHash: dest)")
              && before(rule, "csm.closeAppLink(destHash: dest)", "ensure(nodeHex: node)"),
          "the relink: the close counted as its own, then home's link closed, then a fresh one opened")
    check(!rule.contains("appLinkRequest(") && !rule.contains("appLinkSend("), "the request is not sent again")
    let onStatus = body(link, "private func onStatus(node: String, status: UInt8) {")
    check(before(onStatus, ".linkDown(closed: status == 0)", "RfedBackup.shared.linkDown(node: node)")
              && onStatus.contains("} else if !Self.announcesOldVersion(nodeHex: node) {"),
          "the relink's close is not told to RfedBackup as a link that went down")
    check(body(link, "func reset() {").contains("relinks[node]?.stackStopped()"), "a stop of the stack ends every link's generation")

    let csm = source("Retichat/Services/ConnectionStateManager.swift")
    let send = body(csm, "func appLinkRequest(destHash: Data,")
    check(send.contains("awaitAppLinkActive(client: client, destHash: destHash, within: 5.0) else { return .notSent }")
              && send.contains("client.appLinkRequestAsync(\n            destHash: destHash, path: path,\n            payload: payload, timeoutSecs: 5.0"),
          "a fast route: the 5 s budget, unchanged, and the outcome kept")
    let slow = body(csm, "private func slowRouteSend(")
    check(slow.contains("payload: payload, timeoutSecs: 0"), "a slow route: no deadline, so never 'no answer'")
    check(csm.contains("await appLinkRequest(destHash: destHash, app: app, aspects: aspects,\n                             path: path, payload: payload).answer"),
          "appLinkSend keeps its answer-or-nil for its callers")

    let client = source("Retichat/Services/LxmfClient.swift")
    check(client.contains("unbox.cont.resume(returning: AppLinkRequestOutcome(status: status, bytes: bytesPtr, count: bytesLen))"),
          "the trampoline keeps the FFI's status apart")

    let backup = source("Retichat/Services/RfedBackup.swift")
    check(backup.contains("var judgingHome: Bool { core.judgingHome }"), "RfedBackup says when it judges home's link")

    let rules = source("Retichat/Services/RfedHomeRelink.swift")
    for clock in ["asyncAfter", "Timer", "Task.sleep", "sleep("] {
        check(!rules.contains(clock) && !rule.contains(clock), "no timer in the rule or its wiring: \(clock)")
    }
}

@main
enum RfedHomeRelinkTests {
    static func main() {
        testUnansweredOnHomeRelinksOnce()
        testUnansweredAgainOnTheRelinkedLinkDoesNotRelink()
        testAnAnswerOnTheRelinkedLinkEndsTheMark()
        testTheBackupsLinkWhileItServesIsNeverRelinked()
        testAStaleOutcomeFromAnOldLinkDoesNothing()
        testSeveralTimeoutsTogetherRelinkOnce()
        testAnswersAndOtherFailuresDoNothing()
        testNotWhileHomesLinkIsJudged()
        testTheReplacedLinksEventsBeforeTheCloseIsReported()
        testAMarkGoesWithItsLink()
        testACloseNotReportedLeavesNothingWaiting()
        testTheStackStopping()
        testTheFFIOutcome()
        testTheWiring()
        if failures.isEmpty {
            print("all home relink tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
