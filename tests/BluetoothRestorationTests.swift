// BluetoothRestorationTests.swift
//
// iOS keeps a saved RNode's and a nearby RTNode's Bluetooth connection,
// pending connect and scan going after the system ends a suspended Retichat,
// and relaunches it in the background when something happens on one, but
// only for a CBCentralManager made with a restore identifier. Neither had
// one, so once iOS ended the app, a message over Bluetooth waited until the
// user opened it (James, 2026-10-23: can a message arrive in the background
// when Bluetooth to an RNode or RTNode is the only interface? Then "Do this
// task here").
//
// Run from the workspace root with:
//
//   swiftc -o /private/tmp/claude-501/bluetooth-restoration \
//     Retichat-ios/Retichat/Services/BluetoothRestoration.swift \
//     Retichat-ios/tests/BluetoothRestorationTests.swift && \
//     /private/tmp/claude-501/bluetooth-restoration
//
// The rules are pure; the coordinators and the app delegate need
// CoreBluetooth, UIKit and the FFI, so that they follow them is asserted on
// their source, like RNodeSlotRulesTests.swift does.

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

// MARK: - The rules

func testIdentifiers() {
    check(BluetoothRestoration.rnodeCentral == "com.retichat.rnode.central",
          "the RNode central's restore identifier is fixed",
          BluetoothRestoration.rnodeCentral)
    check(BluetoothRestoration.rtnodeCentral == "com.retichat.rtnode.central",
          "the RTNode central's restore identifier is fixed",
          BluetoothRestoration.rtnodeCentral)
    check(BluetoothRestoration.rnodeCentral != BluetoothRestoration.rtnodeCentral,
          "the two centrals are restored apart")
}

// On the iPad (2026-10-23) a Bluetooth relaunch reached didFinishLaunching
// with no launch options at all and in the same application state as a
// user's launch, so neither tells it apart: bluetoothd then gave up after
// 15 s ("Session Resurrected by not live") and dropped the RNode. The stack
// starts at every launch that has a Bluetooth radio to restore instead.
func testStartAtLaunch() {
    let starts = BluetoothRestoration.startsStackAtLaunch(savedRNode:rtnodeSwitchOn:)
    check(!starts(false, false), "no Bluetooth radio: the stack starts as before, when the app comes up")
    check(starts(true, false), "an enabled saved RNode: the stack starts at launch")
    check(starts(false, true), "the Nearby RTNode switch on: the stack starts at launch")
    check(starts(true, true), "and with both")
}

// James, 2026-12-18: an RNode hands the phone every packet it hears and its
// firmware sends a channel report every 7.5 s, and each wakes a suspended
// Retichat. "RNodes in the background", off by default, lets the RNodes go
// when a background run ends.
func testRNodesInBackground() {
    let releases = BluetoothRestoration.releasesRNodes(appActive:backgroundEnabled:)
    check(releases(false, false), "in the background with the setting off, the RNodes are let go")
    check(!releases(false, true), "with it on, they stay linked, as before")
    check(!releases(true, false) && !releases(true, true), "in the foreground they are never let go")
}

func testStrays() {
    let a = UUID(), b = UUID(), c = UUID()
    check(BluetoothRestoration.strays(restored: [a, b, c], saved: [a, c]) == [b],
          "a kept connection no saved RNode wants is dropped")
    check(BluetoothRestoration.strays(restored: [a], saved: [a]).isEmpty,
          "a saved RNode's is kept")
    check(BluetoothRestoration.strays(restored: [], saved: [a]).isEmpty,
          "nothing kept, nothing dropped")
}

// MARK: - The source

func sourceFile(_ components: [String]) throws -> String {
    let url = components.reduce(
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    ) { $0.appendingPathComponent($1) }
    return try String(contentsOf: url, encoding: .utf8)
}

/// From `marker` up to the next member function or the end of its type.
func member(_ source: String, _ marker: String) -> String {
    guard let start = source.range(of: marker) else { return "" }
    let rest = source[start.upperBound...]
    let ends = ["\n    func ", "\n    private func ", "\n    @MainActor func ", "\n}\n"]
        .compactMap { rest.range(of: $0)?.lowerBound }
    return String(rest[..<(ends.min() ?? rest.endIndex)])
}

func count(_ text: String, _ needle: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

/// The needles appear in `text` in this order.
func ordered(_ text: String, _ needles: [String]) -> Bool {
    var from = text.startIndex
    for needle in needles {
        guard let r = text.range(of: needle, range: from..<text.endIndex) else { return false }
        from = r.upperBound
    }
    return true
}

func read(_ components: [String]) -> String? {
    do {
        return try sourceFile(components)
    } catch {
        check(false, "reads \(components.joined(separator: "/"))", String(describing: error))
        return nil
    }
}

func testRNodeCoordinator() {
    guard let coord = read(["Retichat", "Services", "RNodeInterfaceCoordinator.swift"]) else { return }

    check(coord.contains("CBCentralManagerOptionRestoreIdentifierKey: BluetoothRestoration.rnodeCentral"),
          "RNode: the central is made under its restore identifier")
    check(count(coord, "CBCentralManager(") == 1, "RNode: one central, still made in start()")

    let restore = member(coord, "willRestoreState dict:")
    check(restore.contains("CBCentralManagerRestoredStatePeripheralsKey"),
          "RNode: willRestoreState takes the connections iOS kept")
    check(restore.contains(".delegate = self"), "RNode: and becomes their delegate")
    check(!restore.contains("cancelPeripheralConnection(") && !restore.contains(".connect("),
          "RNode: and calls nothing on the central before it is powered on")
    check(restore.contains("post(name: BluetoothRestoration.restored"),
          "RNode: and says so, for the app delegate's background time")

    let flush = member(coord, "func flushPendingConnects(")
    check(flush.contains("BluetoothRestoration.strays("), "RNode: a kept connection no slot wants is found")
    check(flush.contains("cancelPeripheralConnection("), "RNode: and dropped")
    check(ordered(flush, ["guard let central = central, central.state == .poweredOn", "restored"]),
          "RNode: once the central is powered on")

    let connect = member(coord, "func connect(slot:")
    check(connect.contains("peripheral.state == .connected"),
          "RNode: a kept connection is set up again, not dialled")
    check(connect.contains("central.connect(peripheral, options: nil)"), "RNode: any other is dialled as before")

    let characteristics = member(coord, "didDiscoverCharacteristicsFor service:")
    check(characteristics.contains("tx.isNotifying"),
          "RNode: a kept subscription goes straight on to the radio handshake")
}

func testRTNodeCoordinator() {
    guard let coord = read(["Retichat", "Services", "RTNodeBluetoothCoordinator.swift"]) else { return }

    check(coord.contains("CBCentralManagerOptionRestoreIdentifierKey: BluetoothRestoration.rtnodeCentral"),
          "RTNode: the central is made under its restore identifier")
    check(count(coord, "CBCentralManager(") == 1, "RTNode: one central, still made in start()")

    let restore = member(coord, "willRestoreState dict:")
    check(restore.contains("CBCentralManagerRestoredStatePeripheralsKey"),
          "RTNode: willRestoreState takes the connections iOS kept")
    check(!restore.contains("cancelPeripheralConnection("),
          "RTNode: and calls nothing on the central before it is powered on")
    check(restore.contains("post(name: BluetoothRestoration.restored"),
          "RTNode: and says so, for the app delegate's background time")

    // The engine starts new and has no link for a kept connection, and none
    // can be made for one (it dials only what it has seen advertise): each
    // is dropped, the RTNode advertises again, and the scan finds it.
    let state = member(coord, "func bluetoothStateChanged(")
    check(ordered(state, ["case .poweredOn:", "dropRestored(", "applyScan()"]),
          "RTNode: on power on, kept connections are dropped before scanning")
    check(member(coord, "func dropRestored(").contains("cancelPeripheralConnection("),
          "RTNode: by cancelling them")
}

func testAppDelegate() {
    guard let app = read(["Retichat", "RetichatApp.swift"]) else { return }

    let launch = member(app, "didFinishLaunchingWithOptions launchOptions:")
    check(!launch.contains(".bluetoothCentrals"),
          "launch: no reliance on the launch options, which a SwiftUI app does not get")
    check(launch.contains("BluetoothRestoration.startsStackAtLaunch(savedRNode: repository.hasEnabledRNode"),
          "launch: by the rules, from the saved interfaces")
    check(ordered(launch, ["repository.configure(modelContext:", "BluetoothRestoration.startsStackAtLaunch(",
                           "repository.startService()"]),
          "launch: the stack starts (re-making both centrals) after the store is set up")
    check(ordered(launch, ["forName: BluetoothRestoration.restored", "beginBackgroundExecution(repository:"]),
          "launch: a restored central keeps the app running a while")

    guard let repo = read(["Retichat", "Services", "ChatRepository.swift"]) else { return }
    let enabled = member(repo, "var hasEnabledRNode:")
    check(enabled.contains("$0.enabled") && enabled.contains("InterfaceKind.rnode.rawValue"),
          "repository: an enabled saved RNode, as finishStartService picks them")
}

/// From `marker` to the end of its block (the next line that closes at the
/// member's indent).
func block(_ source: String, _ marker: String) -> String {
    guard let start = source.range(of: marker) else { return "" }
    let rest = source[start.upperBound...]
    return String(rest[..<(rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex)])
}

func testRNodesInBackgroundWiring() {
    guard let coord = read(["Retichat", "Services", "RNodeInterfaceCoordinator.swift"]),
          let app = read(["Retichat", "RetichatApp.swift"]),
          let prefs = read(["Retichat", "Services", "UserPreferences.swift"]),
          let vm = read(["Retichat", "Views", "Settings", "SettingsViewModel.swift"]),
          let view = read(["Retichat", "Views", "Settings", "SettingsView.swift"]) else { return }

    let pause = member(coord, "func pauseForBackground(")
    check(ordered(pause, ["self.paused = true", "cancelPeripheralConnection(", "deregisterInterface(slot: slot)"]),
          "RNode: letting go cancels each link and deregisters its interface")
    check(pause.contains("pendingReconnect?.cancel()") && pause.contains("pendingConnects.removeAll()"),
          "RNode: and leaves nothing to reconnect")
    check(ordered(member(coord, "func resumeAfterBackground("),
                  ["self.paused = false", "pendingConnects.append(", "flushPendingConnects()"]),
          "RNode: back in the foreground, every slot is dialled again as start does")
    check(member(coord, "func scheduleReconnect(").contains("!self.paused"),
          "RNode: no backoff reconnect while let go")
    check(member(coord, "func handleDisconnect(").contains("if paused"),
          "RNode: a disconnect while let go schedules nothing")
    check(member(coord, "didConnect peripheral:").contains("if paused"),
          "RNode: a connect completing while let go is cancelled")
    check(member(coord, "func stop()").contains("self.paused = false"),
          "RNode: a stopped coordinator starts again not let go")

    let run = member(app, "func beginBackgroundExecution(")
    check(count(run, "self.releaseRNodesIfOff()") == 2,
          "app: the RNodes are let go when a background run ends and when it expires")
    check(ordered(run, ["repository.persist()", "self.releaseRNodesIfOff()", "endBackgroundTask"]),
          "app: after the run's sends and polls")
    let release = member(app, "func releaseRNodesIfOff(")
    check(release.contains("BluetoothRestoration.releasesRNodes(") && release.contains("pauseForBackground()"),
          "app: by the rule")
    check(ordered(app, ["case .active:", "RNodeInterfaceCoordinator.shared.resumeAfterBackground()", "case .background:"]),
          "app: and linked again when it comes back")
    check(member(app, "didFinishLaunchingWithOptions launchOptions:")
            .contains("savedRNode: repository.hasEnabledRNode && UserPreferences.shared.rnodeBackgroundEnabled"),
          "launch: a saved RNode starts the stack at launch only when it is kept in the background")

    check(member(prefs, "var rnodeBackgroundEnabled:").contains("defaults.bool(forKey: Keys.rnodeBackgroundEnabled)"),
          "setting: off when never set")
    check(block(vm, "var hasChanges: Bool {").contains("rnodeBackgroundEnabled != originalRnodeBackgroundEnabled"),
          "settings: a change to it can be applied")
    check(!block(vm, "var needsRestart: Bool {").contains("rnodeBackgroundEnabled"),
          "settings: with no restart")
    check(member(vm, "func apply()").contains("prefs.rnodeBackgroundEnabled = rnodeBackgroundEnabled"),
          "settings: Apply saves it")
    check(view.contains("rnodeBackgroundCard") && view.contains("$vm.rnodeBackgroundEnabled"),
          "settings: the switch is shown")
}

@main
enum BluetoothRestorationTests {
    static func main() {
        testIdentifiers()
        testStartAtLaunch()
        testRNodesInBackground()
        testStrays()
        testRNodeCoordinator()
        testRTNodeCoordinator()
        testAppDelegate()
        testRNodesInBackgroundWiring()

        if failures.isEmpty {
            print("all Bluetooth state restoration tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
