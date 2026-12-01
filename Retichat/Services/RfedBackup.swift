//
//  RfedBackup.swift
//  Retichat
//
//  The backup node (RFed-spec-next RFed.md §7; app-links
//  APPS-NEW-PROTOCOL-PLAN.md §7, "How each client does it (stage 7)"). Besides
//  its home node the device registers with a second node, its backup node,
//  silently: the node keeps everything for the device and sends it nothing
//  (§7.1). The app brings the backup's lists in step with home's, turns to the
//  backup when it finds home down, and back when home answers again:
//
//    - In step: after the run that follows a hello at home, and after any
//      change to the device's own registrations, when the lists differ from
//      what was last brought to the backup or that hello is a day old: a
//      silent hello there (active while the backup is activated), the same
//      differences as after a hello at home, nothing pulled, the link closed.
//    - Over: the link to home made at a start or a wake cannot be made (it
//      never comes up, or closes before its hello is answered; a refused hello
//      is an answer): an active hello at the backup with `since`, the seconds
//      since the device last heard from home; the backup serves, as the node
//      in use (RfedLink.serving), and the whole run follows its hello. Home
//      is linked first at each start: the backup gets no active hello before
//      home is found down, its registration there kept active or not.
//    - Back: at the first hello home answers while the backup serves, after
//      home's run: a silent hello at the backup, what that answer lists as
//      waiting pulled, the link closed. Each answer says which hello it
//      answers; the backup is recorded silent only on an accepted silent
//      hello with no other hello to it in flight after it, and an active one
//      that lands last has the silent hello said again.
//    - Giving up a node (another home or backup chosen, backup switched off,
//      `no_backup`): its hello, active or silent as it was there, what waits
//      pulled, then `/forget`, also when the hello was refused.
//
//  No timer and no retry: each step follows an event, and a step that fails
//  waits for the next event (DESIGN_PRINCIPLES §3). The rules and the runs are
//  on Foundation alone between the markers below, so that
//  tests/RfedBackupTests.swift runs them against a fake of RfedBackupOps;
//  RfedBackup, after them, is the app's side.
//

import Foundation

// BEGIN RfedBackupCore

/// How a hello was said at a node (RfedLink.sayHello).
enum RfedHelloSaid: Equatable {
    /// On the link held there, or as the opening of a new link: its outcome comes.
    case said
    /// A link there is opening, whose hello may have gone before this one was
    /// wanted: its outcome says which hello it was (active or silent).
    case opening
    /// Not said: no stack, a bad node hash, or a node of an old version.
    case notSaid
}

/// What the backup's runs do on the network, and what they read of the app.
@MainActor
protocol RfedBackupOps: AnyObject {
    /// Seconds since 1970.
    var now: Double { get }
    /// The home node, the backup switch, "Automatic Backup Node" and the
    /// user's backup choice (Settings).
    var home: String { get }
    var backupOn: Bool { get }
    var automatic: Bool { get }
    var chosen: String { get }
    /// `/backup` at `node` (home), read: `["ok": true, "link": hex or
    /// NSNull]`, or `["ok": false, "reason": ...]`.
    func askBackup(node: String) async -> [String: Any]
    /// The node at `link` home named, as `nodeHeard` takes a node's announce,
    /// when Reticulum holds it; else nil, once its path is asked for.
    func backupNamed(link: String) -> [String: Any]?
    /// This device's own registrations, as the backup node is to hold them.
    func ownLists() -> RfedBackupLists
    /// Say at `node` the hello `RfedBackupCore.helloAt` gives: again on the
    /// link held there, else as the opening of a new link. A hello said is
    /// told back with `helloSaid`; its outcome, which says whether the hello
    /// answered was active, as `helloOutcome`; an accepted one's run as
    /// `answered`.
    func hello(node: String) -> RfedHelloSaid
    /// The differences the hello's answer `hello` shows at `node`, sent:
    /// subscriptions, the Distro and its announce, relays; nothing pulled.
    /// True when each one was taken.
    func bringInStep(node: String, hello: [String: Any]) async -> Bool
    /// What `hello` lists as waiting at `node`, pulled.
    func pullWaiting(node: String, hello: [String: Any]) async
    /// `/forget` at `node` (§3.6): after its hello, or on a link that says
    /// none, in place of it. True when the node answered `[true]`.
    func forget(node: String) async -> Bool
    /// Close the link to `node`.
    func close(node: String)
    /// Keep the record across restarts.
    func keep(_ kept: RfedBackupKept)
    /// Whether the backup serves this device now, the node in use in home's place.
    func serve(_ serving: Bool)
    /// The backup node or the node in use changed: what follows them does.
    func nodesChanged()
    /// The user's backup choice answered `no_backup`: Settings' field is
    /// emptied, and the user is told.
    func dropChoice(_ node: String)
    func log(_ line: String)
}

/// The backup's rules and runs (RFed.md §7.3), driven by the events of the
/// app's links and screens, one call each.
@MainActor
final class RfedBackupCore {
    /// Why a hello was said at a node: what its outcome and its run do.
    enum Why: Hashable { case inStep, over, wake, giveUp }

    private(set) var kept: RfedBackupKept
    private unowned let ops: RfedBackupOps

    /// The link address (hex) home named as the backup, while its announce
    /// is awaited (`take`); nil otherwise.
    private(set) var named: String?
    /// A `/backup` request at home under way: one at a time.
    private(set) var askingHome = false
    /// The nodes that answered `no_backup` in this run: not taken again in
    /// it, whoever names them.
    private(set) var refusedBackup = Set<String>()
    /// The backup serves this device in this run, as the node in use: home
    /// was found down at a start or a wake, or a wake named the backup
    /// (§7.3). Not kept across restarts: each start links home first, and
    /// the backup gets no active hello until home is found down.
    private(set) var serving = false {
        didSet { if serving != oldValue { ops.serve(serving) } }
    }
    /// Home accepted a hello in this run. Until it has, a backup whose
    /// registration is recorded active gets no hello: home first.
    private var homeAnswered = false
    /// The link to home made at a start or a wake is judged (§7.3).
    private(set) var judgingHome = false
    /// Hellos said, their outcomes awaited: node → why.
    private var asked: [String: Why] = [:]
    /// Accepted hellos whose run is still to come: node → why.
    private var accepted: [String: Set<Why>] = [:]
    /// The hellos said at a node whose outcome has not come (`helloSaid`):
    /// with one in flight after an outcome, that outcome is not the node's
    /// last word (§3.2: "the last hello decides").
    private var inFlight: [String: Int] = [:]
    /// Nodes where `/forget` goes in place of a hello: their links say none.
    private(set) var withoutHello = Set<String>()
    /// The runs under way at home: a registration changed during one waits
    /// for its end, which brings the backup in step.
    private var homeRuns = 0
    /// An in-step run under way, one more asked during it, and one asked
    /// whatever the lists say (the Distro's announce changed, §5.2).
    private(set) var inStepRunning = false
    private var inStepAgain = false
    private var inStepForced = false

    init(ops: RfedBackupOps, kept: RfedBackupKept) {
        self.ops = ops
        self.kept = kept
    }

    // MARK: - The nodes

    private static func normal(_ hex: String) -> String {
        hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var home: String { Self.normal(ops.home) }

    /// The backup node: with "Automatic Backup Node" on, the node home named;
    /// with it off, the user's choice; never home; "" while backup is off or
    /// none is known.
    var backup: String {
        UserPreferences.backupNode(on: ops.backupOn, automatic: ops.automatic, chosen: ops.chosen,
                                   named: kept.automatic, home: ops.home)
    }

    /// The node this device is served by: the backup while it serves.
    var inUse: String { UserPreferences.nodeInUse(home: ops.home, backup: backup, serving: serving) }

    /// Whether `node` holds this device's home lists: home, or the backup.
    func holdsHomeLists(_ node: String) -> Bool {
        let node = Self.normal(node)
        return node == home || (!backup.isEmpty && node == backup)
    }

    private func isGivenUp(_ node: String) -> Bool {
        kept.givenUp[node] != nil && node != home && node != backup
    }

    /// The hello this device says at `node` (§3.2): at the backup node active
    /// only while it serves, with `since` at the hello that activates it, and
    /// silent otherwise; as it was at a node given up; nil where `/forget`
    /// goes in place of a hello; active everywhere else.
    func helloAt(_ node: String) -> (active: Bool, since: Int64?)? {
        let node = Self.normal(node)
        if withoutHello.contains(node) { return nil }
        if isGivenUp(node), let active = kept.givenUp[node] { return (active, nil) }
        guard node == backup, node != home else { return (true, nil) }
        guard serving else { return (false, nil) }
        return (true, kept.activationAnswered ? nil : since())
    }

    /// The seconds since the device last heard from home; nil when it never has.
    func since() -> Int64? {
        guard kept.homeHeardAt > 0 else { return nil }
        return Int64(max(0, (ops.now - kept.homeHeardAt).rounded(.up)))
    }

    /// Whether the run after an accepted hello at `node` is `answered`'s
    /// rather than the whole run RfedHello runs at home: at a node given up,
    /// at the backup while it does not serve, and for an in-step run alone.
    func takes(_ node: String) -> Bool {
        let node = Self.normal(node)
        if isGivenUp(node) { return true }
        guard !backup.isEmpty, node == backup else { return false }
        return !serving || accepted[node] == [.inStep]
    }

    // MARK: - The stack

    /// At each start: this run's state begins anew (home is linked first),
    /// and the `/forget` still owed at each node given up goes now.
    func started() {
        stopped()
        refusedBackup = []
        for node in kept.givenUp.keys.sorted() {
            if isGivenUp(node) { say(node, .giveUp) } else { kept.givenUp[node] = nil }
        }
        keep()
    }

    /// The stack stopped: no outcome comes for what was said on it.
    func stopped() {
        serving = false
        named = nil
        homeAnswered = false
        judgingHome = false
        asked = [:]
        accepted = [:]
        inFlight = [:]
        withoutHello = []
        homeRuns = 0
        inStepRunning = false
        inStepAgain = false
    }

    // MARK: - Home

    /// The app links home at a start, a wake, or home's announce while the
    /// backup serves: that link is judged (§7.3).
    func linkingHome() {
        judgingHome = true
    }

    /// An answer or a push on `node`'s link: from home, when the device last
    /// heard from it.
    func heard(from node: String) {
        guard Self.normal(node) == home else { return }
        kept.homeHeardAt = ops.now
        keep()
    }

    /// A hello said at `node` (`RfedHelloSaid.said`): its outcome is to come.
    func helloSaid(node: String) {
        inFlight[Self.normal(node), default: 0] += 1
    }

    /// A hello's outcome at `node`: accepted, or not, with the node's reason
    /// ("no answer" when none came); `active`, the hello answered.
    func helloOutcome(node: String, accepted ok: Bool, reason: String?, active: Bool) {
        let node = Self.normal(node)
        if let count = inFlight[node], count > 0 { inFlight[node] = count - 1 }
        if node == home {
            homeOutcome(ok, reason)
            return
        }
        let why = asked.removeValue(forKey: node)
        if ok {
            accepted[node, default: []].formUnion(why.map { [$0] } ?? [])
            if node == backup { backupAccepted(active: active) }
            return
        }
        let unreachable = reason == nil || reason == "no answer"
        if reason == "no_backup", node == backup, !serving {
            noBackup(node)
            return
        }
        switch why {
        case .giveUp?:
            if unreachable {
                ops.log("\(node.prefix(8)), given up, could not be reached for /forget: its registrations there end by themselves (§10)")
                kept.givenUp[node] = nil
                keep()
            } else {
                forgetWithoutHello(node)
            }
        case .inStep?:
            ops.log("in step: the backup \(node.prefix(8)) did not accept the hello (\(reason ?? "no answer")); the next event brings it in step")
            inStepRunning = false
            inStepAgain = false
        case .over?:
            ops.log("over: the backup \(node.prefix(8)) could not be linked either (\(reason ?? "no answer")); the next start or wake tries again")
        case .wake?:
            ops.log("a wake named the backup \(node.prefix(8)); its hello was not accepted (\(reason ?? "no answer"))")
        case nil:
            break
        }
    }

    /// An accepted hello at the backup: its registration there is what that
    /// hello said, the last word while no other hello to it is in flight
    /// after it. Recorded silent only then. One that is not what this device
    /// wants there, with none in flight after it, has the wanted hello said
    /// again on its link: an active hello that lands after the silent one
    /// (the Android check on the M5, 2026-11-25) is made silent so.
    private func backupAccepted(active: Bool) {
        let node = backup
        let more = (inFlight[node] ?? 0) > 0
        if active {
            if !kept.activated || !kept.activationAnswered || !kept.backOwed {
                kept.activated = true
                kept.activationAnswered = true
                // What arrives there while it is active is pulled before it is recorded silent.
                kept.backOwed = true
                keep()
            }
        } else if !more, kept.activated {
            kept.activated = false
            kept.activationAnswered = false
            keep()
        }
        guard !more, kept.activated != serving else { return }
        ops.log("the backup \(node.prefix(8)) is \(kept.activated ? "active" : "silent") there but \(serving ? "serves" : "does not serve"): its hello again")
        if !serving { inStepRunning = true }
        say(node, serving ? .over : .inStep)
    }

    private func homeOutcome(_ ok: Bool, _ reason: String?) {
        // A refused hello at home is an answer, not a home that is down.
        let answered = ok || (reason != nil && reason != "no answer")
        guard answered else {
            guard judgingHome else { return }
            judgingHome = false
            homeDown()
            return
        }
        judgingHome = false
        kept.homeHeardAt = ops.now
        keep()
        guard ok else { return }
        let first = !homeAnswered
        homeAnswered = true
        if serving {
            serving = false
            ops.log("back: home answered; home is the node in use again, and after its run the backup's hello is silent")
            ops.nodesChanged()
        }
        if first { askHomeIfWanted() }
    }

    /// `node`'s link went down: nothing said on it is in flight any more,
    /// and a hello asked there with no outcome came on no link. Home's link at
    /// a start or a wake that never came up is home down.
    func linkDown(node: String) {
        let node = Self.normal(node)
        inFlight[node] = nil
        if node == home {
            guard judgingHome else { return }
            judgingHome = false
            homeDown()
            return
        }
        guard asked[node] != nil else { return }
        helloOutcome(node: node, accepted: false, reason: "no answer", active: false)
    }

    /// Home is down as the app sees it: with a backup known, the backup
    /// serves, after an active hello with `since` (§7.3, "Over").
    private func homeDown() {
        let node = backup
        guard !node.isEmpty else {
            ops.log("home cannot be linked, and no backup node is known")
            return
        }
        if !serving {
            serving = true
            if !kept.activated {
                kept.activated = true
                kept.activationAnswered = false
            }
            kept.backOwed = true
            ops.log("over: home cannot be linked; the backup \(node.prefix(8)) serves, since \(since().map(String.init) ?? "nil") s")
            keep()
            ops.nodesChanged()
        }
        say(node, .over)
    }

    // MARK: - A hello and its run

    private func say(_ node: String, _ why: Why) {
        asked[node] = why
        // A link opening there (`.opening`): its outcome says which hello it was, and one not wanted is said again then.
        guard ops.hello(node: node) != .notSaid else {
            ops.log("the hello at \(node.prefix(8)) could not be said")
            helloOutcome(node: node, accepted: false, reason: "no answer", active: false)
            return
        }
    }

    /// The run after an accepted hello at a node `takes` gives this: at a
    /// node given up, what waits pulled, then `/forget`, and its link
    /// closed; at the backup while it does not serve, once its silent hello
    /// is the last word there, what waits pulled when it was active, then
    /// its lists brought in step when due, the link closed after; at the
    /// backup that serves, for an in-step run alone, its lists brought in step.
    func answered(node: String, hello: [String: Any]) async {
        let node = Self.normal(node)
        accepted[node] = nil
        if isGivenUp(node) {
            await ops.pullWaiting(node: node, hello: hello)
            let forgot = await ops.forget(node: node)
            ops.log("given up \(node.prefix(8)): what waited pulled; /forget \(forgot ? "answered [true]" : "not answered [true]")")
            kept.givenUp[node] = nil
            keep()
            // No hello there again: a home given up had its channels moved to
            // the new home before (SettingsView, as Android and the web do).
            ops.close(node: node)
            return
        }
        guard node == backup else { return }
        if serving {
            if inStepDue() { await bringInStep(node, hello: hello) }
            endInStep()
            return
        }
        // Still recorded active there, or another hello to it in flight: the
        // run of that hello's outcome, the last word, decides.
        guard !kept.activated, (inFlight[node] ?? 0) == 0 else { return }
        if kept.backOwed {
            await ops.pullWaiting(node: node, hello: hello)
            kept.backOwed = false
            keep()
            ops.log("back: what waited at the backup \(node.prefix(8)) pulled; its registration is silent")
        }
        // The differences when due (what an in-step run asked for may have been the back step alone).
        if inStepDue() { await bringInStep(node, hello: hello) }
        // Closed, unless it serves now or another hello is on its way there.
        if !serving, asked[node] == nil, (inFlight[node] ?? 0) == 0 { ops.close(node: node) }
        endInStep()
    }

    private func bringInStep(_ node: String, hello: [String: Any]) async {
        let lists = ops.ownLists()
        let all = await ops.bringInStep(node: node, hello: hello)
        if all {
            kept.brought = lists
            kept.broughtTo = node
            kept.broughtAt = ops.now
            inStepForced = false
            keep()
        }
        ops.log("in step at the backup \(node.prefix(8)): \(all ? "brought" : "not all taken; the next event brings the rest")")
    }

    /// RfedHello's runs at `node`: begun, and ended. After the run that
    /// follows a hello at home the backup is brought in step when due; the
    /// whole run at the backup that serves brought its lists in step.
    func runStarted(node: String) {
        if Self.normal(node) == home { homeRuns += 1 }
    }

    func runEnded(node: String) {
        let node = Self.normal(node)
        if node == home {
            homeRuns = max(0, homeRuns - 1)
            registrationsChanged()
            return
        }
        guard node == backup, serving else { return }
        accepted[node] = nil
        kept.brought = ops.ownLists()
        kept.broughtTo = node
        kept.broughtAt = ops.now
        keep()
        endInStep()
    }

    // MARK: - In step

    /// A change to the device's own registrations, or the end of home's run:
    /// the backup brought in step when due (§7.3, §10). One run at a time; a
    /// change during one asks for one more after it.
    func registrationsChanged() {
        guard !backup.isEmpty, homeRuns == 0 else { return }
        // A backup recorded active while home is not found down nor has
        // answered (a start): home first, and no hello to the backup yet.
        if kept.activated, !serving, !homeAnswered { return }
        if inStepRunning {
            inStepAgain = true
            return
        }
        guard inStepDue() else { return }
        inStepRunning = true
        say(backup, .inStep)
    }

    /// The Distro's announce changed: the backup gets the new one (§5.2) at
    /// an in-step run, whatever the lists say.
    func announceChanged() {
        inStepForced = true
        registrationsChanged()
    }

    /// Whether the backup is to be brought in step: its lists differ from
    /// what was last brought there, that hello is a day old or more, or, while
    /// it does not serve, its registration is to be made silent or what waits
    /// there pulled.
    func inStepDue() -> Bool {
        let node = backup
        guard !node.isEmpty else { return false }
        return inStepForced || (!serving && (kept.activated || kept.backOwed))
            || kept.broughtTo != node || kept.brought != ops.ownLists() || ops.now - kept.broughtAt >= 24 * 3600
    }

    private func endInStep() {
        guard inStepRunning else { return }
        inStepRunning = false
        if inStepAgain {
            inStepAgain = false
            registrationsChanged()
        }
    }

    // MARK: - Wakes and announces

    /// A wake that names `node` (§6.3): one naming the backup links there
    /// with an active hello, and the backup serves until home answers again
    /// (the app links home at each wake). With `sayHello` false the caller
    /// says it (RfedCollect). True when the wake names the backup.
    @discardableResult
    func woken(naming node: String, sayHello: Bool = true) -> Bool {
        let node = Self.normal(node)
        guard !backup.isEmpty, node == backup else { return false }
        if !serving {
            serving = true
            if !kept.activated {
                kept.activated = true
                kept.activationAnswered = false
            }
            kept.backOwed = true
            ops.log("a wake named the backup \(node.prefix(8)): it serves this device until home answers")
            keep()
            ops.nodesChanged()
        }
        if sayHello { say(node, .wake) }
        return true
    }

    /// The notification extension said an active hello at the backup for a
    /// wake that named it, and the backup accepted it
    /// (PendingNotification.takeBackupActivated): the registration there is
    /// active, and what arrives there waits for the way back. Recorded as the
    /// app's own activation is; nothing is said now. The next hello home
    /// accepts, after home's run, makes the registration silent again and
    /// pulls what waits there (`registrationsChanged`, `answered`).
    func activatedByExtension(node: String) {
        let node = Self.normal(node)
        guard !backup.isEmpty, node == backup else { return }
        guard !kept.activated || !kept.activationAnswered || !kept.backOwed else { return }
        kept.activated = true
        kept.activationAnswered = true
        kept.backOwed = true
        keep()
        ops.log("the notification extension activated the backup \(node.prefix(8)) at a wake: the way back follows home's next hello")
    }

    /// A node's rfed.link announce heard, a path response included: home's,
    /// while the backup serves, links home again (§7.3); that of the node
    /// home named is taken (`take`). True when it was home's and the app is
    /// to link home again.
    @discardableResult
    func nodeHeard(node: String, link: String, usable: Bool, offersBackup: Bool, hops: Int?) -> Bool {
        let node = Self.normal(node)
        if let named, named == Self.normal(link) {
            take(node: node, usable: usable, offersBackup: offersBackup, hops: hops)
        }
        return node == home && serving
    }

    /// James, 2026-11-25: "Have the phone query the RFed node for a backup
    /// node. It gets set on the phone automatically. User gets a setting that
    /// enables automatic backup node". A phone drops the announces it did not
    /// ask for, so it cannot pick the nearest node that offers backup itself.
    /// With backup and "Automatic Backup Node" on and no node named, home is
    /// asked (`/backup`, RFed.md §7.2, item 25) at the first hello it accepts
    /// after a start, and after Settings change home or the backup; not
    /// while the backup serves. One request at a time; after one that names
    /// none or fails, home is asked again at the next start. The node named
    /// is taken once Reticulum holds its announce, at once or with the path
    /// response asked for.
    func askHomeIfWanted() {
        guard ops.backupOn, ops.automatic, kept.automatic.isEmpty, !serving, !askingHome else { return }
        askingHome = true
        let asked = home
        Task {
            let answer = await ops.askBackup(node: asked)
            askingHome = false
            guard asked == home else { return }
            guard answer["ok"] as? Bool == true else {
                ops.log("home \(asked.prefix(8)) named no backup node (\(answer["reason"] as? String ?? "unreadable")); asked again at the next start")
                return
            }
            guard let link = (answer["link"] as? String).map(Self.normal), link.count == 32 else {
                ops.log("home \(asked.prefix(8)) knows no node to name as the backup; asked again at the next start")
                return
            }
            named = link
            if let held = ops.backupNamed(link: link) {
                take(node: held["node"] as? String ?? "", usable: held["usable"] as? Bool ?? false,
                     offersBackup: held["backup"] as? Bool ?? false, hops: held["hops"] as? Int)
            } else {
                ops.log("home \(asked.prefix(8)) named the backup node at \(link.prefix(8)): its announce is asked for")
            }
        }
    }

    /// The node home named, as its announce says: taken as the backup when it
    /// is of this standard, takes backups, is not home and did not answer
    /// `no_backup` in this run; then brought in step. Kept until the user
    /// changes home or the backup settings, or it answers `no_backup`.
    private func take(node: String, usable: Bool, offersBackup: Bool, hops: Int?) {
        named = nil
        let node = Self.normal(node)
        let refusal: String? = node.count != 32 ? "no identity is known for it"
            : !usable ? "it is not of this standard"
            : !offersBackup ? "its announce says it takes no backups"
            : node == home ? "it is home"
            : refusedBackup.contains(node) ? "it answered no_backup in this run"
            : nil
        if let refusal {
            ops.log("the node home named, \(node.prefix(8)), is not taken: \(refusal)")
            return
        }
        guard ops.backupOn, ops.automatic, kept.automatic.isEmpty else { return }
        kept.automatic = node
        kept.brought = nil
        kept.broughtTo = ""
        ops.log("the backup node home named: \(node.prefix(8)), \(hops.map { "\($0) hop(s)" } ?? "no path held")")
        keep()
        ops.nodesChanged()
        registrationsChanged()
    }

    // MARK: - Giving a node up

    /// The backup refused its silent hello with `no_backup` (§7.1): it is
    /// given up, with `/forget` in place of the hello, and the choice dropped.
    private func noBackup(_ node: String) {
        ops.log("the backup \(node.prefix(8)) answered no_backup: given up")
        if !ops.automatic, node == Self.normal(ops.chosen) { ops.dropChoice(node) }
        if node == kept.automatic { kept.automatic = "" }
        refusedBackup.insert(node)
        kept.activated = false
        kept.activationAnswered = false
        kept.backOwed = false
        kept.brought = nil
        kept.broughtTo = ""
        inStepRunning = false
        inStepAgain = false
        keep()
        forgetWithoutHello(node)
        ops.nodesChanged()
    }

    private func forgetWithoutHello(_ node: String) {
        withoutHello.insert(node)
        Task {
            let forgot = await ops.forget(node: node)
            ops.log("\(node.prefix(8)) given up: its hello refused; /forget in its place \(forgot ? "answered [true]" : "not answered [true]")")
            withoutHello.remove(node)
            kept.givenUp[node] = nil
            keep()
            ops.close(node: node)
        }
    }

    /// Settings were applied; before them home was `oldHome` and the backup
    /// `oldBackup`. A node given up (another home or backup, backup off) gets
    /// its hello, active or silent as it was there, the pull, then `/forget`
    /// (§7.3); one that is home or the backup again is not given up. The
    /// node home named is dropped when home changed, or backup or "Automatic
    /// Backup Node" is off: the home node in use is asked again. With
    /// `stackRunning` false (the stack restarts) the next start does it.
    func settingsApplied(oldHome: String, oldBackup: String, stackRunning: Bool) {
        let (oldHome, oldBackup) = (Self.normal(oldHome), Self.normal(oldBackup))
        named = nil
        if oldHome != home || !ops.backupOn || !ops.automatic { kept.automatic = "" }
        let newBackup = backup
        var givingUp: [String] = []
        if oldBackup != newBackup {
            if !oldBackup.isEmpty, oldBackup != home {
                kept.givenUp[oldBackup] = kept.activated
                givingUp.append(oldBackup)
            }
            kept.activated = false
            kept.activationAnswered = false
            kept.backOwed = false
            serving = false
            // An in-step run at the old backup is its give-up now: the new backup's run is not held behind it.
            inStepRunning = false
            inStepAgain = false
        }
        if oldHome != home, !oldHome.isEmpty, oldHome != newBackup {
            kept.givenUp[oldHome] = true
            givingUp.append(oldHome)
        }
        if oldHome != home || oldBackup != newBackup {
            kept.brought = nil
            kept.broughtTo = ""
        }
        kept.givenUp[home] = nil
        if !newBackup.isEmpty { kept.givenUp[newBackup] = nil }
        keep()
        ops.nodesChanged()
        guard stackRunning else { return }
        for node in givingUp { say(node, .giveUp) }
        askHomeIfWanted()
        registrationsChanged()
    }

    private func keep() {
        ops.keep(kept)
    }
}

/// What Settings shows of the backup (plain words, as the other settings).
enum RfedBackupSettings {
    /// What is wrong with an entry in the Backup RFed Node field; nil when
    /// it is empty (no backup node) or a node of 32 hex other than home.
    static func problem(entry: String, home: String) -> String? {
        let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !entry.isEmpty else { return nil }
        guard entry.count == 32, entry.allSatisfy(\.isHexDigit) else {
            return "A node identity hash is 32 hex characters"
        }
        let home = home.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entry == home ? "The backup node cannot be your RFed node" : nil
    }

    /// With "Automatic Backup Node" on: the node the RFed node named, or that
    /// none is named yet.
    static func namedLine(named: String) -> String {
        named.isEmpty ? "Not named yet: your RFed node is asked when Retichat next reaches it" : named
    }

    /// The line that says which node is in use while the backup is activated.
    static func inUseLine(home: String, inUse: String) -> String? {
        guard !inUse.isEmpty, inUse != home else { return nil }
        return "In use now: the backup node \(inUse.prefix(8))…, while your RFed node cannot be reached"
    }
}

// END RfedBackupCore

/// The app's side of the backup: RfedBackupCore's events from the links,
/// RfedHello's runs, the screens and the wakes, and its steps on rfed.link
/// (RfedLink, RfedHello, RfedNotifyRegistrar).
@MainActor
final class RfedBackup: RfedBackupOps {
    static let shared = RfedBackup()

    private var core: RfedBackupCore!
    private weak var repository: ChatRepository?
    private var listening = false
    /// The backup's hello as last set on its link (node, serving, answered):
    /// set again only when it changes.
    private var helloSet: String?

    private init() {
        core = RfedBackupCore(ops: self, kept: UserPreferences.shared.rfedBackupKept)
    }

    // MARK: - Read by the links and the runs

    /// The hello this device says at `node`; nil for none (`/forget` in its place).
    func helloAt(_ node: String) -> (active: Bool, since: Int64?)? { core.helloAt(node) }

    /// Whether `node` holds this device's home lists: home, or the backup.
    func holdsHomeLists(_ node: String) -> Bool { core.holdsHomeLists(node) }

    /// Whether the run after a hello accepted at `node` is the backup's.
    func takes(node: String) -> Bool { core.takes(node) }

    /// Whether `node` (hex identity hash) is the backup node.
    func isBackup(_ node: String) -> Bool {
        let backup = core.backup
        return !backup.isEmpty && RfedLink.normal(node) == backup
    }

    /// Whether the wake address's node link `link` is the backup node's.
    func isBackup(link: Data) -> Bool {
        let backup = core.backup
        return !backup.isEmpty && RfedLink.destHash(nodeHex: backup) == link
    }

    // MARK: - Events

    /// At each start of the stack, before home is linked.
    func start(repository: ChatRepository) {
        self.repository = repository
        listen()
        core.started()
        takeExtensionActivation()
        writeRoute()
        watchAnnounces()
    }

    /// The notification extension's active hello at the backup for a wake
    /// that named it (PendingNotification.takeBackupActivated), taken into
    /// the record at a start and before each hello home accepts is acted
    /// on: the way back follows that hello's run (§7.3). One for another
    /// node than the backup now is let go.
    private func takeExtensionActivation() {
        guard let link = PendingNotification.takeBackupActivated() else { return }
        let backup = core.backup
        guard let mine = RfedLink.destHash(nodeHex: backup), mine.hexString == link else {
            log("the notification extension activated \(link.prefix(8)), which is not the backup now: nothing recorded")
            return
        }
        core.activatedByExtension(node: backup)
    }

    func stackStopped() {
        core.stopped()
        helloSet = nil
    }

    /// The app links home at a start or a wake: that link is judged.
    func linkingHome() { core.linkingHome() }

    /// Whether home's link is being judged: the hello said there at a start
    /// or a wake decides whether home is down (RfedLink's relink waits on it).
    var judgingHome: Bool { core.judgingHome }

    /// While the backup serves the app links home again each time it hears
    /// home's announce (§7.3).
    func linkHomeAgain() {
        guard core.serving else { return }
        linkHome()
    }

    /// The app links home (its hello on the link up, or on one opened for
    /// it), and that link is judged: one that cannot be made turns to the
    /// backup (§7.3, "Over").
    private func linkHome() {
        core.linkingHome()
        _ = RfedLink.shared.sayHello(nodeHex: home)
    }

    func heard(from node: String) { core.heard(from: node) }

    /// A hello's outcome at `node`; `active`, the hello answered (RfedLink).
    func helloOutcome(node: String, answer: [String: Any], active: Bool) {
        let ok = answer["ok"] as? Bool == true
        if ok, RfedLink.normal(node) == home { takeExtensionActivation() }
        core.helloOutcome(node: node, accepted: ok, reason: ok ? nil : answer["reason"] as? String, active: active)
    }

    /// A hello said at `node`, its outcome to come (RfedLink.sayHello).
    func helloSaid(node: String) { core.helloSaid(node: node) }

    func linkDown(node: String) { core.linkDown(node: node) }

    func answered(node: String, hello: [String: Any]) async { await core.answered(node: node, hello: hello) }

    func runStarted(node: String) { core.runStarted(node: node) }

    func runEnded(node: String) { core.runEnded(node: node) }

    /// A change to this device's own registrations: a channel joined or left,
    /// its wake flag, the Distro registered or removed, a relay added or taken off.
    func registrationsChanged() { core.registrationsChanged() }

    /// The Distro's announce changed (the Announce Display Name).
    func announceChanged() { core.announceChanged() }

    /// A wake through a push bridge naming `link`, a node's link address
    /// (16 bytes), while the stack runs: one naming the backup links there
    /// (§7.3); and at each wake the app links home, as at a start ("app,
    /// started or woken: link to home ... hello, active; pull").
    func woken(link: Data?) {
        if let link, isBackup(link: link) { core.woken(naming: core.backup) }
        linkHome()
    }

    /// A wake naming the backup node `node` (RfedCollect), its hello said by
    /// the caller. True when `node` is the backup.
    func woken(naming node: String, sayHello: Bool) -> Bool {
        core.woken(naming: node, sayHello: sayHello)
    }

    /// The node a bridge's push names (`rfed.wake`, opened with the alias
    /// while the stack runs), as its link address; nil when it cannot be read.
    func wakeNode(_ userInfo: [AnyHashable: Any]) -> Data? {
        let alias = RfedNotifyRegistrar.shared.aliasHandle
        guard alias != 0, let rfed = userInfo["rfed"] as? [String: Any], let wake64 = rfed["wake"] as? String,
              let encrypted = Data(base64Encoded: wake64), !encrypted.isEmpty,
              let wake = RfedProtocol.openWake(alias: alias, encrypted: encrypted, home: []),
              wake["ok"] as? Bool == true else { return nil }
        return (wake["node"] as? String).flatMap { Data(hexString: $0) }
    }

    /// Settings were applied (SettingsView): `oldHome` and `oldBackup` as
    /// they were before. `stackRunning` false: the stack restarts, and its
    /// start gives up the nodes given up.
    func settingsApplied(oldHome: String, oldBackup: String, stackRunning: Bool) {
        core.settingsApplied(oldHome: oldHome, oldBackup: oldBackup, stackRunning: stackRunning)
    }

    /// The backup node, and the node home named (Settings).
    var backupNode: String { core.backup }
    var namedByHome: String { core.kept.automatic }

    private func listen() {
        guard !listening else { return }
        listening = true
        RfedProtocol.onNodeHeard { json in
            Task { @MainActor in RfedBackup.shared.nodeHeard(json) }
        }
    }

    private func nodeHeard(_ json: String) {
        guard let said = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let node = said["node"] as? String else { return }
        let homeAgain = core.nodeHeard(node: node, link: said["link"] as? String ?? "",
                                       usable: said["usable"] as? Bool ?? false,
                                       offersBackup: said["backup"] as? Bool ?? false, hops: said["hops"] as? Int)
        if homeAgain { linkHomeAgain() }
    }

    /// Home's rfed.link announce, and the backup's, pass the app's drop of
    /// announces (UserPreferences.dropAnnounces; Transport's watchlist):
    /// home's is the event on which the app links home again while the
    /// backup serves (§7.3). Other nodes' pass only as path responses: the
    /// node home names is heard so (RfedBackupCore.askHomeIfWanted).
    private func watchAnnounces() {
        for node in [home, core.backup] where !node.isEmpty {
            if let link = RfedLink.destHash(nodeHex: node) { RetichatBridge.shared.watchAnnounce(destHash: link) }
        }
    }

    /// Where the notification extension finds the backup node: a wake that
    /// names it is acted on, and its pulls go there (NotificationService).
    private func writeRoute() {
        let backup = core.backup
        guard let link = RfedLink.destHash(nodeHex: backup) else {
            PendingNotification.writeBackupRoute(nil)
            return
        }
        let sources = [
            RfedChannelClient.rfedDestHash(identityHashHex: backup, app: "rfed", aspects: ["node"]),
            RfedChannelClient.rfedDestHash(identityHashHex: backup, app: "lxmf", aspects: ["propagation"]),
        ].filter { $0.count == 32 }
        PendingNotification.writeBackupRoute(PendingNotification.DistroPullRoute(destination: link.hexString, sources: sources))
    }

    // MARK: - RfedBackupOps

    var now: Double { Date().timeIntervalSince1970 }
    var home: String { RfedLink.normal(UserPreferences.shared.effectiveRfedNodeIdentityHash) }
    var backupOn: Bool { UserPreferences.shared.rfedBackupOn }
    var automatic: Bool { UserPreferences.shared.rfedBackupAutomatic }
    var chosen: String { UserPreferences.shared.rfedBackupNodeIdentityHash }

    func askBackup(node: String) async -> [String: Any] {
        guard let data = RfedProtocol.request(["path": "/backup"]) else { return ["ok": false, "reason": "unreadable"] }
        return RfedProtocol.read("/backup", await RfedLink.shared.request(nodeHex: node, path: "/backup", payload: data))
    }

    func backupNamed(link: String) -> [String: Any]? { RfedProtocol.backupNamed(linkHex: link) }

    func ownLists() -> RfedBackupLists { RfedHello.shared.ownLists(backup: core.backup) }

    func hello(node: String) -> RfedHelloSaid { RfedLink.shared.sayHello(nodeHex: node) }

    func bringInStep(node: String, hello: [String: Any]) async -> Bool {
        await RfedHello.shared.bringInStep(node: node, hello: hello)
    }

    func pullWaiting(node: String, hello: [String: Any]) async {
        await RfedHello.shared.pullWaiting(node: node, hello: hello)
    }

    func forget(node: String) async -> Bool {
        await RfedNotifyRegistrar.shared.deregisterFrom(oldRfedIdentityHashHex: node)
    }

    func close(node: String) { RfedLink.shared.close(nodeHex: node) }

    func keep(_ kept: RfedBackupKept) {
        UserPreferences.shared.rfedBackupKept = kept
        refreshBackupHello()
    }

    /// The backup serves, or no longer does: the node in use follows
    /// (UserPreferences.rfedNodeInUse, read by RfedLink.serving), and so does
    /// the hello its link says.
    func serve(_ serving: Bool) {
        UserPreferences.shared.rfedBackupServing = serving
        refreshBackupHello()
    }

    /// A link to the backup that opens from now on, the app-links reopen of
    /// one among them, says the hello as it stands now (silent, or active
    /// while it serves, with `since`).
    private func refreshBackupHello() {
        guard let core else { return }
        let backup = core.backup
        let hello = "\(backup)/\(core.serving)/\(core.kept.activationAnswered)"
        guard !backup.isEmpty, hello != helloSet else { return }
        helloSet = hello
        RfedLink.shared.refreshHello(nodeHex: backup)
    }

    func nodesChanged() {
        writeRoute()
        watchAnnounces()
        repository?.followNodeInUse()
    }

    func dropChoice(_ node: String) {
        UserPreferences.shared.rfedBackupNodeIdentityHash = ""
        RfedDistroClient.shared.post(notice: "Your backup RFed node does not take backups: choose another, or switch on Automatic Backup Node")
    }

    func log(_ line: String) { print("[RfedBackup] \(line)") }
}
