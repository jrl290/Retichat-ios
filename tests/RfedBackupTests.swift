// RfedBackupTests.swift
//
// The backup node (RFed-spec-next RFed.md §7; app-links
// APPS-NEW-PROTOCOL-PLAN.md §7, "How each client does it (stage 7)"): the
// choice of the backup, the in-step run, the switch over and back, the wakes
// that name the backup, giving a node up, and what Settings keeps and shows.
// Since the Android check on the M5 (2026-11-25): at a start home is linked
// first, with no active hello at the backup until home is found down; each
// hello's answer says which hello it answers, and the backup is recorded
// silent only on an accepted silent hello with none in flight after it.
//
// RfedBackupCore lives in Retichat/Services/RfedBackup.swift between the
// BEGIN/END RfedBackupCore markers (Foundation only); the test lifts that
// block out and runs it against a fake of RfedBackupOps that records each
// step on the network. UserPreferences.swift gives the kept record and the
// rules of the backup node and the node in use. The wiring (the links, the
// runs, the extension, Settings) needs UIKit, SwiftUI and the FFI, so it is
// asserted on the source, as the other wiring tests here do. Run from the
// workspace root with:
//
//   { echo 'import Foundation'; \
//     sed -n '/^\/\/ BEGIN RfedBackupCore/,/^\/\/ END RfedBackupCore/p' \
//     Retichat-ios/Retichat/Services/RfedBackup.swift; } \
//     > /private/tmp/claude-501/RfedBackupCore.swift && \
//   swiftc -parse-as-library -o /private/tmp/claude-501/rfed-backup \
//     /private/tmp/claude-501/RfedBackupCore.swift \
//     Retichat-ios/Retichat/Services/UserPreferences.swift \
//     Retichat-ios/Retichat/Services/ChannelActivity.swift \
//     Retichat-ios/tests/RfedBackupTests.swift && \
//     /private/tmp/claude-501/rfed-backup
//
// Exits with status 0 on success, 1 on any failure.

import Foundation

nonisolated(unsafe) var failures: [String] = []

func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL"): \(what)")
    if !ok { failures.append(what) }
}

// UserPreferences.swift uses the app's Data hex helpers
// (PropagationNodeManager.swift), which need the whole app; the same two here.
extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var out = Data()
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// A node of 32 hex: home is A.
func node(_ c: Character) -> String { String(repeating: c, count: 32) }
let A = node("a"), B = node("b"), C = node("c"), D = node("d"), E = node("e")

/// RfedBackupOps on no network: each step is recorded, in order.
@MainActor
final class FakeOps: RfedBackupOps {
    var now: Double = 2_000_000
    var home = A
    var backupOn = true
    var automatic = true
    var chosen = ""
    /// What home answers to `/backup`: no node named, unless a test says.
    var backupAnswer: [String: Any] = ["ok": true, "link": NSNull()]
    /// The nodes home was asked at, in order.
    var asks: [String] = []
    /// What Reticulum holds of each link home may name; a link not here has its path asked for.
    var held: [String: [String: Any]] = [:]
    var pathsAsked: [String] = []
    var lists = RfedBackupLists(channels: [node("1"): true], distros: [node("2")], relays: [node("3") + "/" + node("4")])
    var steps: [String] = []
    var logs: [String] = []
    /// How the next hellos are said (`.said` by default).
    var helloSaid: RfedHelloSaid = .said
    /// The mode of the last hello said at each node: what its answer answers.
    var lastMode: [String: Bool] = [:]
    var kept: RfedBackupKept?
    var serving = false
    var nodesChangedCount = 0
    var dropped: [String] = []
    var forgetAnswer = true
    var allTaken = true
    /// Runs while the differences go: a change the user makes meanwhile.
    var duringDifferences: (() -> Void)?
    weak var core: RfedBackupCore?

    func ownLists() -> RfedBackupLists { lists }
    func askBackup(node: String) async -> [String: Any] {
        asks.append(node)
        return backupAnswer
    }
    func backupNamed(link: String) -> [String: Any]? {
        if let said = held[link] { return said }
        pathsAsked.append(link)
        return nil
    }
    func hello(node: String) -> RfedHelloSaid {
        let hello = core?.helloAt(node)
        let said = hello.map { ($0.active ? "active" : "silent") + ($0.since.map { " since \($0)" } ?? "") } ?? "none"
        steps.append("hello \(node.prefix(1)) \(said)\(helloSaid == .opening ? " (link opening)" : "")")
        if helloSaid == .said {
            lastMode[node] = hello?.active ?? false
            core?.helloSaid(node: node)
        }
        return helloSaid
    }
    func bringInStep(node: String, hello: [String: Any]) async -> Bool {
        steps.append("differences \(node.prefix(1))")
        let during = duringDifferences
        duringDifferences = nil
        during?()
        return allTaken
    }
    func pullWaiting(node: String, hello: [String: Any]) async { steps.append("pull \(node.prefix(1))") }
    func forget(node: String) async -> Bool {
        steps.append("forget \(node.prefix(1))\(core?.helloAt(node) == nil ? " in place of the hello" : "")")
        return forgetAnswer
    }
    func close(node: String) { steps.append("close \(node.prefix(1))") }
    func keep(_ kept: RfedBackupKept) { self.kept = kept }
    func serve(_ serving: Bool) { self.serving = serving }
    func nodesChanged() { nodesChangedCount += 1 }
    func dropChoice(_ node: String) {
        dropped.append(node)
        chosen = ""
    }
    func log(_ line: String) { logs.append(line) }
}

/// The fakes, alive for the whole run: the core holds its ops unowned, as
/// RfedBackup (a singleton) is held in the app.
@MainActor var keptAlive: [FakeOps] = []

@MainActor
func backup(_ kept: RfedBackupKept = RfedBackupKept(), _ set: (FakeOps) -> Void = { _ in }) -> (RfedBackupCore, FakeOps) {
    let ops = FakeOps()
    keptAlive.append(ops)
    set(ops)
    let core = RfedBackupCore(ops: ops, kept: kept)
    ops.core = core
    core.started()
    ops.steps = []
    return (core, ops)
}

/// A record whose backup is `node` (the automatic choice), in step a moment ago.
func inStep(at node: String, lists: RfedBackupLists, now: Double) -> RfedBackupKept {
    var kept = RfedBackupKept()
    kept.automatic = node
    kept.brought = lists
    kept.broughtTo = node
    kept.broughtAt = now - 60
    kept.homeHeardAt = now - 60
    return kept
}

/// Let the tasks the core starts run to their next suspension.
@MainActor
func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

/// The node accepted the last hello said there: its outcome, then its run as
/// RfedHello runs it (the backup's own where the core takes it, else the
/// whole run), and the run's end.
@MainActor
func accept(_ core: RfedBackupCore, _ ops: FakeOps, _ node: String, active: Bool? = nil) async {
    core.helloOutcome(node: node, accepted: true, reason: nil, active: active ?? ops.lastMode[node] ?? false)
    core.runStarted(node: node)
    if core.takes(node) { await core.answered(node: node, hello: [:]) }
    core.runEnded(node: node)
}

/// Home found down at a start: the backup serves, its active hello accepted.
@MainActor
func over(_ core: RfedBackupCore, _ ops: FakeOps) async {
    core.linkingHome()
    core.linkDown(node: A)
    await accept(core, ops, B)
    ops.steps = []
}

// MARK: - The backup node home names (§7.3; James, 2026-11-25)

/// The link addresses home names: B's and C's.
let LB = node("7"), LC = node("8")

/// A node's announce as app-links hands it over.
func heardNode(_ node: String, link: String, usable: Bool = true, backup: Bool = true, hops: Int? = 1) -> [String: Any] {
    ["node": node, "link": link, "usable": usable, "backup": backup, "hops": hops.map { $0 as Any } ?? NSNull()]
}

@MainActor
func testHomeIsAskedAfterAHelloItAcceptsAndTheNodeItNamesIsTaken() async {
    let (core, ops) = backup { $0.backupAnswer = ["ok": true, "link": LB]; $0.held[LB] = heardNode(B, link: LB) }
    check(core.backup.isEmpty, "none named yet: no backup")
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    await settle()
    check(ops.asks == [A], "home is asked for a backup node after the hello it accepts (\(ops.asks))")
    check(core.backup == B && ops.kept?.automatic == B, "the node it names, its announce held, is the backup, kept across restarts")
    check(ops.steps == ["hello b silent"], "and brought in step at once, with a silent hello (\(ops.steps))")
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    await settle()
    check(ops.asks == [A], "with a node named, home is not asked again")
}

@MainActor
func testANamedNodeNotHeldIsTakenFromItsPathResponse() async {
    let (core, ops) = backup { $0.backupAnswer = ["ok": true, "link": LC] }
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    await settle()
    check(ops.pathsAsked == [LC] && core.named == LC && core.backup.isEmpty,
          "a link whose announce is not held: its path is asked for, and the backup is not known yet")
    core.nodeHeard(node: D, link: node("9"), usable: true, offersBackup: true, hops: 0)
    check(core.backup.isEmpty, "another node's announce is not taken")
    core.nodeHeard(node: C, link: LC, usable: true, offersBackup: true, hops: 2)
    check(core.backup == C && core.named == nil && ops.steps == ["hello c silent"],
          "its path response makes it the backup, brought in step (\(ops.steps))")
}

@MainActor
func testOnlyAVersion3NodeThatTakesBackupsOtherThanHomeIsTaken() async {
    let refused: [([String: Any], String)] = [(heardNode(B, link: LB, usable: false), "a node of another version"),
                                             (heardNode(B, link: LB, backup: false), "a node whose announce says no backup"),
                                             (heardNode(A, link: LB), "home itself")]
    for (said, why) in refused {
        let (core, ops) = backup { $0.backupAnswer = ["ok": true, "link": LB]; $0.held[LB] = said }
        core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
        await settle()
        check(core.backup.isEmpty && ops.steps.isEmpty, "\(why) is not taken")
    }
    // None named, a refusal, no answer: nothing; home is asked again at the next start (§7.3).
    let answers: [[String: Any]] = [["ok": true, "link": NSNull()], ["ok": false, "reason": "no answer"]]
    for answer in answers {
        let (core, ops) = backup { $0.backupAnswer = answer }
        core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
        await settle()
        core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
        await settle()
        check(ops.asks == [A], "nothing named: not asked again at a later hello of the same run (\(ops.asks))")
        core.started()
        core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
        await settle()
        check(ops.asks == [A, A] && core.backup.isEmpty, "asked again at the next start (\(ops.asks))")
    }
    // Backup off, or Automatic Backup Node off: home is not asked.
    let off: [(FakeOps) -> Void] = [{ $0.backupOn = false }, { $0.automatic = false }]
    for set in off {
        let (core, ops) = backup(RfedBackupKept(), set)
        core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
        await settle()
        check(ops.asks.isEmpty, "home is asked only with backup and Automatic Backup Node on")
    }
}

@MainActor
func testAutomaticTakesTheNodeNamedElseTheUsersChoiceNeverHome() async {
    var kept = RfedBackupKept()
    kept.automatic = C
    let (core, ops) = backup(kept) { $0.chosen = D }
    check(core.backup == C, "automatic: the node home named, whatever the field holds")
    ops.automatic = false
    check(core.backup == D, "automatic off: the user's choice")
    ops.chosen = A
    check(core.backup.isEmpty, "a choice that is home is no backup")
    ops.backupOn = false
    check(core.backup.isEmpty && core.inUse == A, "backup off: none, and home is in use")
}

@MainActor
func testNoBackupGivesUpTheBackupAndClearsTheChoice() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.lists.channels[node("5")] = false
    core.registrationsChanged()
    check(ops.steps == ["hello b silent"], "in step: a silent hello at the backup")
    ops.backupAnswer = ["ok": true, "link": LB]
    ops.held[LB] = heardNode(B, link: LB)
    core.helloOutcome(node: B, accepted: false, reason: "no_backup", active: false)
    await settle()
    check(core.kept.automatic.isEmpty && core.backup.isEmpty, "no_backup clears the node named")
    check(Array(ops.steps.prefix(3)) == ["hello b silent", "forget b in place of the hello", "close b"],
          "/forget goes in place of the refused hello, then the link closes (\(ops.steps))")
    check(core.kept.givenUp.isEmpty, "nothing owed there after it")
    check(ops.asks.isEmpty, "home is asked at the next start, not at once (\(ops.asks))")
    core.askHomeIfWanted()
    await settle()
    check(ops.asks == [A] && core.backup.isEmpty, "the node that refused is not taken again in this run, named again")
    core.started()
    ops.steps = []
    ops.held[LC] = heardNode(C, link: LC, hops: 2)
    ops.backupAnswer = ["ok": true, "link": LC]
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    await settle()
    check(ops.asks == [A, A] && core.backup == C && ops.steps == ["hello c silent"],
          "at the next start home is asked, and the node it names is taken and brought in step (\(ops.steps))")

    let (chosen, userOps) = backup(inStep(at: D, lists: FakeOps().lists, now: 2_000_000)) { $0.automatic = false; $0.chosen = D }
    userOps.lists.distros = []
    chosen.registrationsChanged()
    chosen.helloOutcome(node: D, accepted: false, reason: "no_backup", active: false)
    await settle()
    check(userOps.dropped == [D] && chosen.backup.isEmpty && userOps.asks.isEmpty,
          "the user's choice that answers no_backup is dropped from Settings; home is not asked with automatic off")
}

// MARK: - In step (§7.3)

@MainActor
func testAfterHomesRunTheBackupIsBroughtInStepSilentlyAndClosed() async {
    var kept = RfedBackupKept()
    kept.automatic = B
    let (core, ops) = backup(kept)
    core.registrationsChanged()
    await accept(core, ops, B)
    ops.steps = []
    ops.lists.channels[node("5")] = true
    core.runStarted(node: A)
    core.registrationsChanged()
    check(ops.steps.isEmpty, "a change during home's run waits for its end")
    ops.now += 10
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "after home's run: a silent hello at the backup (\(ops.steps))")
    check(core.takes(B), "its run is the backup's, not RfedHello's whole run")
    await accept(core, ops, B)
    check(ops.steps == ["hello b silent", "differences b", "close b"],
          "the differences, nothing pulled, the link closed (\(ops.steps))")
    check(core.kept.brought == ops.lists && core.kept.broughtTo == B && core.kept.broughtAt == ops.now,
          "what was brought, where, and when that hello was, kept")
}

@MainActor
func testInStepOnlyWhenTheListsDifferOrTheHelloIsADayOld() async {
    let ops0 = FakeOps()
    let (core, ops) = backup(inStep(at: B, lists: ops0.lists, now: ops0.now))
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps.isEmpty, "lists in step and the hello a minute old: nothing said")
    ops.now += 24 * 3600
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "a day on, the hello goes again (§10's renewal)")
}

@MainActor
func testAChangeDuringARunAsksForOneMoreAfterIt() async {
    let ops0 = FakeOps()
    let (core, ops) = backup(inStep(at: B, lists: ops0.lists, now: ops0.now))
    ops.lists.channels[node("5")] = true
    core.registrationsChanged()
    ops.lists.channels[node("6")] = true
    core.registrationsChanged()
    core.registrationsChanged()
    core.registrationsChanged()
    check(ops.steps == ["hello b silent"], "one run at a time: one hello for four changes (\(ops.steps))")
    // A channel joined while the differences go, after the lists were taken for them.
    ops.duringDifferences = {
        ops.lists.channels[node("7")] = true
        core.registrationsChanged()
    }
    await accept(core, ops, B)
    check(ops.steps == ["hello b silent", "differences b", "close b", "hello b silent"],
          "a change during the run asks for one more, after it (\(ops.steps))")
    check(core.kept.brought?.channels[node("7")] == nil, "what was brought is what the run took, not the later change")
    await accept(core, ops, B)
    check(ops.steps.count == 6 && Array(ops.steps.suffix(2)) == ["differences b", "close b"]
              && core.kept.brought?.channels[node("7")] == true,
          "and no more than one: the later change brought by it (\(ops.steps))")
}

@MainActor
func testAnInStepRunThatFailsWaitsForTheNextEvent() async {
    let ops0 = FakeOps()
    let (core, ops) = backup(inStep(at: B, lists: ops0.lists, now: ops0.now))
    ops.lists.distros = []
    core.registrationsChanged()
    core.helloOutcome(node: B, accepted: false, reason: "invalid", active: false)
    check(ops.steps == ["hello b silent"] && !core.inStepRunning, "a refused hello ends the run, with no retry")
    core.linkDown(node: B)
    check(ops.steps.count == 1, "its link's close says nothing more")
    core.registrationsChanged()
    check(ops.steps == ["hello b silent", "hello b silent"], "the next event brings it in step")
    core.linkDown(node: B)
    check(!core.inStepRunning, "a link that never came up ends the run too")
}

@MainActor
func testInStepWhileTheBackupServesIsAnActiveHelloAndTheLinkStays() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    await over(core, ops)
    ops.lists.relays = []
    core.registrationsChanged()
    check(ops.steps == ["hello b active"], "while the backup serves its in-step hello is active (\(ops.steps))")
    core.helloOutcome(node: B, accepted: true, reason: nil, active: true)
    check(core.takes(B), "an in-step hello alone is the backup's run, not the whole run")
    await core.answered(node: B, hello: [:])
    check(ops.steps == ["hello b active", "differences b"], "the differences, nothing pulled, the link kept: it is in use (\(ops.steps))")
}

// MARK: - Over (§7.3)

@MainActor
func testHomeThatCannotBeLinkedMakesTheBackupServeWithSince() async {
    let ops0 = FakeOps()
    var kept = inStep(at: B, lists: ops0.lists, now: ops0.now)
    kept.homeHeardAt = ops0.now - 3600
    kept.broughtTo = ""
    let (core, ops) = backup(kept)
    check(core.inUse == A && core.helloAt(B)! == (false, nil), "before: home in use, the backup silent")
    core.linkingHome()
    core.linkDown(node: A)
    check(core.serving && core.kept.activated && core.inUse == B && ops.serving,
          "the link to home never came up: the backup serves, the node in use")
    check(ops.steps == ["hello b active since 3600"], "an active hello at the backup, since = the seconds since home was last heard (\(ops.steps))")
    check(ops.nodesChangedCount == 1, "what follows the node in use is told")
    core.helloOutcome(node: B, accepted: true, reason: nil, active: true)
    check(!core.takes(B), "the whole run follows the hello there, as at home")
    check(core.helloAt(B)! == (true, nil), "since goes only with the hello that activates it")
    core.runEnded(node: B)
    check(core.kept.broughtTo == B, "the whole run brought the backup's lists in step")
}

@MainActor
func testARefusedHelloAtHomeIsAnAnswerNotHomeDown() async {
    let ops0 = FakeOps()
    let (core, ops) = backup(inStep(at: B, lists: ops0.lists, now: ops0.now - 7200))
    ops.now = ops0.now
    core.linkingHome()
    core.helloOutcome(node: A, accepted: false, reason: "invalid", active: true)
    core.linkDown(node: A)
    check(!core.serving && ops.steps.isEmpty, "a refused hello at home is an answer: no switch over")
    check(core.kept.homeHeardAt == ops.now, "and it is hearing from home")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: false, reason: "no answer", active: true)
    check(core.serving && ops.steps == ["hello b active since 0"],
          "a hello that closed before it was answered is home down (\(ops.steps))")
}

@MainActor
func testHomeIsJudgedOnlyWhenTheAppLinksIt() async {
    let ops0 = FakeOps()
    let (core, ops) = backup(inStep(at: B, lists: ops0.lists, now: ops0.now))
    core.linkDown(node: A)
    check(!core.serving && ops.steps.isEmpty, "home's link going down at no start or wake turns to nothing")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    core.linkDown(node: A)
    check(!core.serving, "a link whose hello was answered and closes later is no home down")
}

@MainActor
func testNoBackupKnownNoSwitch() async {
    let (core, ops) = backup()
    core.linkingHome()
    core.linkDown(node: A)
    check(!core.serving && ops.steps.isEmpty && core.inUse == A, "with no backup known home stays the node in use")
}

@MainActor
func testHomeIsHeardFromByItsAnswersAndPushes() async {
    let (core, ops) = backup()
    ops.now = 5_000
    core.heard(from: A)
    check(core.kept.homeHeardAt == 5_000, "an answer or push on home's link: heard from home")
    ops.now = 6_000
    core.heard(from: B)
    check(core.kept.homeHeardAt == 5_000, "another node's is not")
    check(core.since() == 1_000, "since counts from it")
    let (never, _) = backup()
    check(never.since() == nil, "never heard from home: no since")
}

// MARK: - A start with the backup recorded active (the Android check on the M5)

/// A record whose backup B was serving when the app last stopped: its registration there active.
@MainActor
func activeAtB() -> RfedBackupKept {
    var kept = inStep(at: B, lists: FakeOps().lists, now: 2_000_000)
    kept.activated = true
    kept.activationAnswered = true
    kept.backOwed = true
    return kept
}

@MainActor
func testAtAStartHomeIsLinkedFirstAndTheBackupGetsNoHello() async {
    let (core, ops) = backup(activeAtB())
    check(!core.serving && core.inUse == A && !ops.serving, "at a start home is the node in use, the backup's registration recorded active or not")
    check(core.helloAt(B)! == (false, nil), "a link to the backup would say no active hello")
    ops.lists.channels[node("5")] = true
    core.registrationsChanged()
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps.isEmpty, "until home answers or is found down, nothing is said to the backup (\(ops.steps))")
    check(!core.nodeHeard(node: A, link: node("9"), usable: true, offersBackup: true, hops: 1), "home's announce links home again only while the backup serves")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "home answered: after its run the backup's silent hello (\(ops.steps))")
    await accept(core, ops, B)
    check(ops.steps == ["hello b silent", "pull b", "differences b", "close b"] && !core.kept.activated && !core.kept.backOwed,
          "what waited pulled, the lists in step, the link closed; recorded silent (\(ops.steps))")
}

@MainActor
func testAtAStartWithHomeDownTheBackupServesAsItWas() async {
    let (core, ops) = backup(activeAtB())
    core.linkingHome()
    core.linkDown(node: A)
    check(core.serving && core.inUse == B && ops.steps == ["hello b active"],
          "home found down: the backup serves; its registration was active there, so no since (\(ops.steps))")
}

@MainActor
func testTheBackupIsRecordedSilentOnlyWithNoHelloInFlightAfterIt() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    await over(core, ops)
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    check(!core.serving && core.inUse == A && core.kept.activated, "home answered: home in use, the backup still recorded active")
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "the backup's silent hello (\(ops.steps))")
    // Another hello to the backup goes after it (said elsewhere): an active one.
    core.helloSaid(node: B)
    core.helloOutcome(node: B, accepted: true, reason: nil, active: false)
    await core.answered(node: B, hello: [:])
    check(core.kept.activated && !ops.steps.contains("pull b"),
          "the silent hello accepted with another in flight after it: not recorded silent, nothing pulled yet")
    core.helloOutcome(node: B, accepted: true, reason: nil, active: true)
    check(core.kept.activated && ops.steps.last == "hello b silent",
          "the active one landed last: the registration is active there, and the silent hello goes again (\(ops.steps))")
    await accept(core, ops, B)
    check(!core.kept.activated && Array(ops.steps.suffix(2)) == ["pull b", "close b"],
          "its silent hello the last word: recorded silent, what waited pulled, the link closed (\(ops.steps))")
}

@MainActor
func testAnActiveOpeningThatLandsAfterTheSilentHelloIsMadeSilentAgain() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    core.linkingHome()
    core.linkDown(node: A)
    check(ops.steps == ["hello b active since 60"], "over: the backup's link opens with an active hello")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    // The backup's link is still opening: the silent hello cannot go on it, and its opening went active.
    ops.helloSaid = .opening
    core.runStarted(node: A)
    core.runEnded(node: A)
    ops.helloSaid = .said
    check(ops.steps.last == "hello b silent (link opening)", "back: a silent hello wanted while the link opens")
    core.helloOutcome(node: B, accepted: true, reason: nil, active: true)
    check(core.kept.activated && ops.steps.last == "hello b silent",
          "the opening answered active: not recorded silent, the silent hello said on the link now (\(ops.steps))")
    await accept(core, ops, B)
    check(!core.kept.activated && Array(ops.steps.suffix(2)) == ["pull b", "close b"],
          "then recorded silent, what waited pulled, the link closed (\(ops.steps))")
}

// MARK: - Back (§7.3)

@MainActor
func testHomeAnsweringAgainMakesTheBackupSilentAfterPullingWhatWaits() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    await over(core, ops)
    check(core.inUse == B, "the backup serves")
    let changes = ops.nodesChangedCount
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    check(!core.serving && core.inUse == A && !ops.serving, "home answered: home is the node in use again")
    check(ops.nodesChangedCount == changes + 1, "what follows the node in use is told")
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "after home's run: a silent hello at the backup first (\(ops.steps))")
    await accept(core, ops, B)
    check(ops.steps == ["hello b silent", "pull b", "close b"],
          "then what that answer lists as waiting pulled, and the link closed (\(ops.steps))")
    check(!core.kept.activated && !core.kept.backOwed, "the backup recorded silent")
}

@MainActor
func testBackPullsBeforeTheDifferences() async {
    var kept = inStep(at: B, lists: FakeOps().lists, now: 2_000_000)
    kept.backOwed = true
    let (core, ops) = backup(kept)
    ops.lists.channels[node("9")] = false
    core.runStarted(node: A)
    core.runEnded(node: A)
    await accept(core, ops, B)
    check(ops.steps == ["hello b silent", "pull b", "differences b", "close b"],
          "an owed pull goes first, then the lists brought in step (\(ops.steps))")
}

// MARK: - Wakes (§6.3, §7.3)

@MainActor
func testAWakeNamingTheBackupLinksThereWithAnActiveHelloAndItServes() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    check(core.woken(naming: B), "the wake names the backup")
    check(core.serving && core.inUse == B && ops.steps == ["hello b active since 60"],
          "an active hello there, and it serves until home answers (\(ops.steps))")
    core.helloOutcome(node: B, accepted: true, reason: nil, active: true)
    check(!core.takes(B), "the whole run follows, as at home")
    check(!core.woken(naming: C) && ops.steps.count == 1, "a wake naming another node is not the backup's")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    core.runStarted(node: A)
    core.runEnded(node: A)
    await accept(core, ops, B)
    check(Array(ops.steps.suffix(3)) == ["hello b silent", "pull b", "close b"] && !core.kept.activated,
          "home answering at that wake makes it silent again (\(ops.steps))")
}

// MARK: - Giving a node up (§7.3)

@MainActor
func testAnotherBackupChosenGivesUpTheOldOneSilentAsItWas() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.automatic = false
    ops.chosen = D
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    check(core.kept.givenUp == [B: false], "B is given up, its hello silent as it was there")
    check(ops.steps == ["hello b silent", "hello d silent"], "its hello, and the new backup's in-step hello (\(ops.steps))")
    check(core.takes(B), "the run at a node given up is the backup's")
    await accept(core, ops, B)
    check(Array(ops.steps.suffix(3)) == ["pull b", "forget b", "close b"], "what waits pulled, then /forget, the link closed (\(ops.steps))")
    check(core.kept.givenUp.isEmpty, "nothing owed after it")
}

@MainActor
func testAnInStepRunAtABackupGivenUpDoesNotHoldTheNextBackupsRun() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.lists.channels[node("5")] = true
    core.registrationsChanged()
    check(ops.steps == ["hello b silent"] && core.inStepRunning, "an in-step run under way at B")
    ops.automatic = false
    ops.chosen = D
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    check(ops.steps == ["hello b silent", "hello b silent", "hello d silent"],
          "B given up, and D brought in step at once, not held behind B's run (\(ops.steps))")
    await accept(core, ops, B)
    check(ops.steps.suffix(3) == ["pull b", "forget b", "close b"], "B's answer runs its give-up (\(ops.steps))")
    await accept(core, ops, D)
    check(ops.steps.suffix(2) == ["differences d", "close d"] && !core.inStepRunning, "D in step, nothing left running")
}

@MainActor
func testAGivenUpNodeWhoseHelloIsRefusedGetsForgetInItsPlace() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.backupOn = false
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    check(ops.steps == ["hello b silent"], "backup switched off: the backup is given up")
    core.helloOutcome(node: B, accepted: false, reason: "invalid", active: false)
    await settle()
    check(ops.steps == ["hello b silent", "forget b in place of the hello", "close b"],
          "/forget, also when the hello was refused (\(ops.steps))")
    check(core.kept.givenUp.isEmpty, "done")
}

@MainActor
func testAGivenUpNodeThatCannotBeReachedIsLeftToExpire() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.automatic = false
    ops.chosen = C
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    core.linkDown(node: B)
    check(!ops.steps.contains { $0.hasPrefix("forget") } && core.kept.givenUp.isEmpty,
          "its registrations there end by themselves (§10): no /forget, nothing owed")
}

@MainActor
func testABackupThatServedGivenUpSaysAnActiveHello() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    await over(core, ops)
    ops.backupOn = false
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    check(ops.steps == ["hello b active"] && !core.serving && core.inUse == A,
          "active as it was there; home is the node in use (\(ops.steps))")
}

@MainActor
func testAnotherHomeGivesUpTheOldHomeAtTheNextStartWithAnActiveHello() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.automatic = false
    ops.chosen = B
    ops.home = E
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: false)
    check(ops.steps.isEmpty && core.kept.givenUp == [A: true], "the stack restarts: the old home is owed its /forget")
    core.stopped()
    core.started()
    check(ops.steps == ["hello a active"], "the next start says its hello, active as it was (\(ops.steps))")
    await accept(core, ops, A)
    check(ops.steps == ["hello a active", "pull a", "forget a", "close a"],
          "the pull before /forget, then the link closed and no hello there again (\(ops.steps))")
}

@MainActor
func testAHomeChangeDropsTheNodeNamedAndAsksTheNewHome() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.home = E
    ops.backupAnswer = ["ok": true, "link": LC]
    ops.held[LC] = heardNode(C, link: LC)
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    await settle()
    check(core.kept.givenUp == [A: true, B: false], "the old home and the node it named are given up (\(core.kept.givenUp))")
    check(ops.asks == [E] && core.backup == C, "the new home is asked, and the node it names is the backup (\(ops.asks))")
}

@MainActor
func testTheExtensionsActivationIsRecordedAndTheWayBackFollowsHomesNextHello() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    core.activatedByExtension(node: C)
    check(!core.kept.activated, "an activation of another node than the backup is let go")
    core.activatedByExtension(node: B)
    check(core.kept.activated && core.kept.activationAnswered && core.kept.backOwed && ops.kept?.activated == true,
          "the extension's active hello at the backup: recorded active, the way back owed, kept across restarts")
    check(ops.steps.isEmpty && !core.serving, "nothing said at once, and the backup does not serve: home first")
    core.linkingHome()
    core.helloOutcome(node: A, accepted: true, reason: nil, active: true)
    core.runStarted(node: A)
    core.runEnded(node: A)
    check(ops.steps == ["hello b silent"], "after home's run, the silent hello at the backup (\(ops.steps))")
    await accept(core, ops, B)
    check(ops.steps.contains("pull b") && !core.kept.activated && !core.kept.backOwed,
          "what waited there pulled, and the backup recorded silent (\(ops.steps))")
}

@MainActor
func testHomeBecomingTheBackupIsNotGivenUp() async {
    let (core, ops) = backup(inStep(at: B, lists: FakeOps().lists, now: 2_000_000))
    ops.home = E
    ops.automatic = false
    ops.chosen = A
    core.settingsApplied(oldHome: A, oldBackup: B, stackRunning: true)
    check(core.kept.givenUp == [B: false], "the old home is the backup now: only the old backup is given up")
    check(ops.steps.contains("hello a silent"), "the old home gets the backup's silent hello (\(ops.steps))")
}

// MARK: - What Settings keeps and shows

func testSettingsState() {
    check(UserPreferences.backupNode(on: true, automatic: true, chosen: D, named: B, home: A) == B, "automatic: the node home named")
    check(UserPreferences.backupNode(on: true, automatic: false, chosen: D.uppercased(), named: B, home: A) == D, "automatic off: the user's choice")
    check(UserPreferences.backupNode(on: true, automatic: true, chosen: D, named: "", home: A).isEmpty, "automatic, none named yet: none")
    check(UserPreferences.backupNode(on: true, automatic: false, chosen: A, named: B, home: A).isEmpty, "never home")
    check(UserPreferences.backupNode(on: true, automatic: true, chosen: "", named: A, home: A).isEmpty, "never home, named either")
    check(UserPreferences.backupNode(on: true, automatic: false, chosen: "xyz", named: B, home: A).isEmpty, "nothing that is not a node")
    check(UserPreferences.backupNode(on: false, automatic: true, chosen: D, named: B, home: A).isEmpty, "backup off: none")
    check(UserPreferences.nodeInUse(home: A, backup: B, serving: true) == B
              && UserPreferences.nodeInUse(home: A, backup: B, serving: false) == A
              && UserPreferences.nodeInUse(home: A, backup: "", serving: true) == A,
          "the node in use: the backup only while it serves and is known")

    let suite = "rfed-backup-tests-\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { check(false, "a scratch defaults suite"); return }
    defer { defaults.removePersistentDomain(forName: suite) }
    check(UserPreferences.rfedBackupOn(defaults), "the Backup Node switch is on by default")
    defaults.set(false, forKey: "rfed_backup_on")
    check(!UserPreferences.rfedBackupOn(defaults), "off once the user turns it off")
    check(UserPreferences.rfedBackupAutomatic(defaults), "Automatic Backup Node is on by default")
    defaults.set(false, forKey: "rfed_backup_automatic")
    check(!UserPreferences.rfedBackupAutomatic(defaults), "off once the user turns it off")

    var kept = RfedBackupKept()
    kept.automatic = B
    kept.activated = true
    kept.homeHeardAt = 1234.5
    kept.brought = RfedBackupLists(channelRows: [[C, true]], distros: [D], relayRows: [[E, NSNull()]])
    kept.broughtTo = B
    kept.broughtAt = 99
    kept.givenUp = [C: true]
    let data = try? JSONEncoder().encode(kept)
    check(data.flatMap { try? JSONDecoder().decode(RfedBackupKept.self, from: $0) } == kept,
          "what is kept across restarts reads back as written")
    check(kept.brought?.relays == [E + "/-"] && kept.brought?.channels == [C: true],
          "the lists in the hello's forms: a relay with no bridge, a channel with its wake flag")

    check(RfedBackupSettings.problem(entry: "", home: A) == nil, "an empty Backup RFed Node: none")
    check(RfedBackupSettings.problem(entry: B, home: A) == nil, "32 hex: the user's choice")
    check(RfedBackupSettings.problem(entry: "1234", home: A) != nil, "not 32 hex: said, not saved")
    check(RfedBackupSettings.problem(entry: A.uppercased(), home: A) != nil, "the RFed node itself: said, not saved")
    check(RfedBackupSettings.namedLine(named: B) == B && RfedBackupSettings.namedLine(named: "").hasPrefix("Not named yet"),
          "with Automatic Backup Node on: the node named, or that none is yet")
    check(RfedBackupSettings.inUseLine(home: A, inUse: B)?.contains("backup node bbbbbbbb") == true
              && RfedBackupSettings.inUseLine(home: A, inUse: A) == nil,
          "a line says which node is in use while the backup serves")
}

// MARK: - The wiring, on the source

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
    let ffi = source("rust/retichat-ffi/src/rfed.rs")
    let header = source("Retichat/Bridge/CRetichatFFI.h")
    let proto = source("Retichat/Services/RfedProtocol.swift")
    check(body(ffi, "pub extern \"C\" fn retichat_rfed_on_node_heard(", "\n}\n").contains("rfed_app::on_node_heard(json_callback(callback, context));")
              && header.contains("int32_t retichat_rfed_on_node_heard(retichat_rfed_json_cb callback, void *context);")
              && proto.contains("_ = retichat_rfed_on_node_heard(jsonTrampoline, keep(\"node heard\", heard))"),
          "on_node_heard is bound as on_propagation_heard is: rfed.rs, the header, RfedProtocol")
    check(body(ffi, "pub extern \"C\" fn retichat_rfed_backup_named(", "\n}\n").contains("rfed_app::backup_named(&link).to_string()")
              && header.contains("char *retichat_rfed_backup_named(const uint8_t *link, uint32_t len);")
              && body(proto, "nonisolated static func backupNamed(linkHex: String)").contains("retichat_rfed_backup_named("),
          "backup_named is bound: rfed.rs, the header, RfedProtocol")
    let app = source("Retichat/Services/RfedBackup.swift")
    check(body(app, "func askBackup(node: String) async -> [String: Any] {").contains("RfedProtocol.request([\"path\": \"/backup\"])")
              && body(app, "func askBackup(node: String) async -> [String: Any] {").contains("RfedLink.shared.request(nodeHex: node, path: \"/backup\", payload: data)")
              && app.contains("core.nodeHeard(node: node, link: said[\"link\"] as? String ?? \"\","),
          "/backup goes on home's link, and each node heard is handed over with its link address")
    check(body(proto, "nonisolated static func setHello(").contains("keepOnce(\"hello:\" + hex(nodeLink) + (active ? \":active\" : \":silent\"), answered)"),
          "a hello set again keeps the callback a hello on its way holds, one for active hellos and one for silent ones")

    let link = source("Retichat/Services/RfedLink.swift")
    let apply = body(link, "private func applyHello(node: String, dest: Data) {")
    check(body(link, "func ensure(nodeHex: String) -> Data? {").contains("applyHello(node: node, dest: dest)")
              && apply.contains("guard let hello = RfedBackup.shared.helloAt(node) else {")
              && apply.contains("RfedProtocol.setHello(nodeLink: dest, active: hello.active, since: hello.since) { json in")
              && apply.contains("RfedLink.shared.helloAnswered(node: node, json: json, active: active)"),
          "each link says the hello the backup wants there, and its answer says which hello it answers")
    let say = body(link, "func sayHello(nodeHex: String) -> RfedHelloSaid {")
    check(say.contains("RfedProtocol.helloAgain(nodeLink: dest) ? .said") && say.contains("status == 1 || status == 2 ? .opening : .said")
              && say.contains("if said == .said { RfedBackup.shared.helloSaid(node: node) }"),
          "a hello goes on the link held, or is told as a link's opening that may have gone before it; those said are counted")
    check(body(link, "func request(nodeHex: String, path: String, payload: Data) async -> Data? {").contains("let node = Self.serving(nodeHex)")
              && body(link, "func status(nodeHex: String) -> Int32 {").contains("Self.serving(nodeHex)")
              && body(link, "func postCost(nodeHex: String) -> Int? {").contains("Self.serving(nodeHex)")
              && body(link, "static func serving(_ nodeHex: String) -> String {").contains("normal(prefs.rfedNodeInUse)"),
          "while the backup serves a request, a status or a post's cost asked of home is the backup's")
    check(before(body(link, "private func helloAnswered(node: String, json: String, active: Bool) {"),
                 "RfedBackup.shared.helloOutcome(node: node, answer: answer, active: active)", "guard answer[\"ok\"] as? Bool == true else {")
              && body(link, "private func onStatus(node: String, status: UInt8) {").contains("RfedBackup.shared.linkDown(node: node)"),
          "every hello's outcome and every link that goes down are told to the backup")
    check(link.contains("RfedLink.onPush(path: path, data: data, from: node)") && link.contains("if answer != nil { RfedBackup.shared.heard(from: node) }"),
          "each answer and push says when home was last heard")
    check(body(link, "func sync(nodeHex: String, client given: LxmfClient? = nil) -> Bool {").contains("guard node == RfedLink.normal(UserPreferences.shared.rfedNodeInUse),"),
          "the LXMF carrier follows the node in use")
    let prefs = source("Retichat/Services/UserPreferences.swift")
    check(prefs.contains("var rfedBackupServing = false") && body(prefs, "var rfedNodeInUse: String {").contains("serving: rfedBackupServing"),
          "the node in use is the backup only while it serves in this run, not as kept from the last: a start links home first")

    let hello = source("Retichat/Services/RfedHello.swift")
    check(before(body(hello, "private func run(node: String, hello: [String: Any]) async {"),
                 "if RfedBackup.shared.takes(node: node) {", "await RfedDistroClient.shared.atHello(")
              && hello.contains("RfedBackup.shared.runStarted(node: node)") && hello.contains("RfedBackup.shared.runEnded(node: node)"),
          "the backup's silent hello and a node given up are the backup's runs; home's run's end brings the backup in step")
    let inStepRun = body(hello, "func bringInStep(node: String, hello: [String: Any]) async -> Bool {")
    check(!inStepRun.contains(".pull(") && !inStepRun.contains("pullListed(") && !inStepRun.contains("syncPropagationNode(")
              && inStepRun.contains("subscribeListed(") && inStepRun.contains("RfedDistroClient.shared.atHello(")
              && inStepRun.contains("RfedNotifyRegistrar.shared.atHello("),
          "the in-step run sends the differences (channels, the Distro, relays) and pulls nothing")
    check(body(hello, "func pullWaiting(node: String, hello: [String: Any]) async {").contains("RfedDistroClient.shared.pull(nodeHex: node)")
              && body(hello, "func pullWaiting(node: String, hello: [String: Any]) async {").contains("channels.pullListed(channelHex: channel, nodeHex: node)"),
          "back and give up pull at that node, the Distro first")
    check(source("Retichat/Services/RfedChannelClient.swift").contains("let mirrored = !node.isEmpty && node == backup ? Self.normalizedHex(UserPreferences.shared.effectiveRfedNodeIdentityHash) : nil"),
          "the backup holds the channels at home")

    let core = source("Retichat/Services/RfedBackup.swift")
    let giveUp = body(core, "        if isGivenUp(node) {\n            await ops.pullWaiting(", "            return\n")
    check(!giveUp.isEmpty && giveUp.contains("ops.close(node: node)") && !giveUp.contains("ops.hello("),
          "a node given up is closed after its /forget, with no hello there again")
    let settings = source("Retichat/Views/Settings/SettingsView.swift")
    check(before(settings, "if rfedNodeChanged {\n            // The channels held at the old RFed node move to the new one",
                 "channelClient.moveChannels(offOldNode: oldRfedIdentityHash, why: \"the RFed node given up\")")
              && before(settings, "channelClient.moveChannels(offOldNode: oldRfedIdentityHash", "RfedBackup.shared.settingsApplied(oldHome: oldRfedIdentityHash, oldBackup: oldBackup,"),
          "a change of home moves the channels held at the old home to the new one before its /forget (as Android and the web)")

    let repo = source("Retichat/Services/ChatRepository.swift")
    check(before(repo, "RfedBackup.shared.start(repository: self)", "configurePropagationStream()\n")
              && before(body(repo, "private func configurePropagationStream() {"), "RfedBackup.shared.linkingHome()", "RfedLink.shared.ensure(nodeHex: identityHex)"),
          "at a start the backup's run begins before home is linked, and that link is judged")
    check(source("Retichat/Services/RfedCollect.swift").contains("RfedBackup.shared.linkingHome()\n        await RfedHello.shared.collect(nodeHex: node)"),
          "at each wake home is linked again and judged")

    let registrar = source("Retichat/Services/RfedNotifyRegistrar.swift")
    check(body(registrar, "func hostWake() {").contains("UserPreferences.shared.effectiveRfedBackupNodeIdentityHash"),
          "the hosted wake address acts on a wake naming the backup")
    let nse = source("NotificationService/NotificationService.swift")
    for pull in ["NotificationService/NSEChannelPull.swift", "NotificationService/NSEDistroPull.swift"] {
        check(source(pull).contains("if round == 1, let backup, answers[0][\"ok\"] as? Bool == true {\n                PendingNotification.writeBackupActivated(link: backup.destination)"),
              "\(pull): the extension's active hello at the backup, accepted, is written to the app group")
    }
    let pending = source("Retichat/Services/PendingNotification.swift")
    check(pending.contains("static func writeBackupActivated(link: String)") && pending.contains("static func takeBackupActivated() -> String?")
              && pending.contains("rfed_backup_activated.txt"), "the app group holds the extension's activation until the app takes it")
    let appSide = source("Retichat/Services/RfedBackup.swift")
    check(before(body(appSide, "    func start(repository: ChatRepository) {"), "core.started()", "takeExtensionActivation()")
              && body(appSide, "    func helloOutcome(node: String, answer: [String: Any], active: Bool) {").contains("if ok, RfedLink.normal(node) == home { takeExtensionActivation() }")
              && body(appSide, "    private func takeExtensionActivation() {").contains("core.activatedByExtension(node: backup)"),
          "the app takes it at a start and before each hello home accepts is acted on")
    check(before(nse, "let backup = PendingNotification.readBackupRoute()", "RfedProtocol.openWake(alias: alias, encrypted: encrypted, home: nodes)")
              && nse.contains("channelPull = NSEChannelPull.run(channelHex: channelHex, identityHandle: client.identityHandle,")
              && nse.contains("via: Self.wakeViaBackup)"),
          "the extension's node list has the backup, and a wake naming it pulls there")

    check(settings.contains("Text(\"Backup Node\")") && settings.contains("Text(\"Backup RFed Node\")")
              && settings.contains("Toggle(isOn: $vm.rfedBackupAutomatic) {") && settings.contains("Text(\"Automatic Backup Node\")")
              && settings.contains("Text(vm.backupNamedLine)")
              && settings.contains("if let inUse = vm.nodeInUseLine {")
              && settings.contains("RfedBackup.shared.settingsApplied(oldHome: oldRfedIdentityHash, oldBackup: oldBackup,")
              && !settings.contains("deregisterFrom("),
          "Settings: the switch, the field, the line in use; a node given up goes through the backup's hello, pull and /forget")
}

@main
enum RfedBackupTests {
    static func main() async {
        await testHomeIsAskedAfterAHelloItAcceptsAndTheNodeItNamesIsTaken()
        await testANamedNodeNotHeldIsTakenFromItsPathResponse()
        await testOnlyAVersion3NodeThatTakesBackupsOtherThanHomeIsTaken()
        await testAutomaticTakesTheNodeNamedElseTheUsersChoiceNeverHome()
        await testNoBackupGivesUpTheBackupAndClearsTheChoice()
        await testAfterHomesRunTheBackupIsBroughtInStepSilentlyAndClosed()
        await testInStepOnlyWhenTheListsDifferOrTheHelloIsADayOld()
        await testAChangeDuringARunAsksForOneMoreAfterIt()
        await testAnInStepRunThatFailsWaitsForTheNextEvent()
        await testInStepWhileTheBackupServesIsAnActiveHelloAndTheLinkStays()
        await testHomeThatCannotBeLinkedMakesTheBackupServeWithSince()
        await testARefusedHelloAtHomeIsAnAnswerNotHomeDown()
        await testHomeIsJudgedOnlyWhenTheAppLinksIt()
        await testNoBackupKnownNoSwitch()
        await testHomeIsHeardFromByItsAnswersAndPushes()
        await testAtAStartHomeIsLinkedFirstAndTheBackupGetsNoHello()
        await testAtAStartWithHomeDownTheBackupServesAsItWas()
        await testTheBackupIsRecordedSilentOnlyWithNoHelloInFlightAfterIt()
        await testAnActiveOpeningThatLandsAfterTheSilentHelloIsMadeSilentAgain()
        await testHomeAnsweringAgainMakesTheBackupSilentAfterPullingWhatWaits()
        await testBackPullsBeforeTheDifferences()
        await testAWakeNamingTheBackupLinksThereWithAnActiveHelloAndItServes()
        await testAnotherBackupChosenGivesUpTheOldOneSilentAsItWas()
        await testAnInStepRunAtABackupGivenUpDoesNotHoldTheNextBackupsRun()
        await testAGivenUpNodeWhoseHelloIsRefusedGetsForgetInItsPlace()
        await testAGivenUpNodeThatCannotBeReachedIsLeftToExpire()
        await testABackupThatServedGivenUpSaysAnActiveHello()
        await testAnotherHomeGivesUpTheOldHomeAtTheNextStartWithAnActiveHello()
        await testAHomeChangeDropsTheNodeNamedAndAsksTheNewHome()
        await testTheExtensionsActivationIsRecordedAndTheWayBackFollowsHomesNextHello()
        await testHomeBecomingTheBackupIsNotGivenUp()
        testSettingsState()
        testTheWiring()
        if failures.isEmpty {
            print("all backup tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
