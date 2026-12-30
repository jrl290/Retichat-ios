// RNodeSlotRulesTests.swift
//
// A saved RNode whose link the coordinator drops after a failure stays red
// and keeps the retry the failure chose (found 2026-10-22 while porting the
// coordinator to Android; James: "Do this task here"). Until then
// cancelPeripheralConnection led to didDisconnectPeripheral with no error,
// and handleDisconnect showed .idle (grey, so the red barely showed) and
// rescheduled with the short backoff, which cancelled the 60 s retry a
// refused subscription (an unpaired radio) had just set: the comment says
// "Don't keep hammering BLE — back off hard".
//
// A failed setup (the RNode did not identify itself) is retried by a timer,
// which does not run while iOS suspends the app: on 2026-12-29, with
// Retichat in the background, the retry after four failed setups ("in 16s")
// never ran until Retichat was opened. In the background a failed setup now
// reconnects at once through iOS, and three in a row stop the tries until
// Retichat is opened (James: "Yes, build them").
//
// Run from the workspace root with:
//
//   swiftc -o /private/tmp/claude-501/rnode-slot-rules \
//     Retichat-ios/Retichat/Services/RNodeSlotRules.swift \
//     Retichat-ios/tests/RNodeSlotRulesTests.swift && \
//     /private/tmp/claude-501/rnode-slot-rules
//
// The rules are pure; the coordinator needs CoreBluetooth and the FFI, so
// that it follows them is asserted on its source, like
// RNodeRadioConfigTests.swift does for the views.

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

// MARK: - After a disconnect

func testAfterDisconnect() {
    func outcome(error: Bool, afterFailure: Bool, retryScheduled: Bool) -> RNodeDisconnectOutcome {
        RNodeSlotRules.afterDisconnect(error: error, droppedAfterFailure: afterFailure, failureScheduledRetry: retryScheduled)
    }
    check(outcome(error: false, afterFailure: false, retryScheduled: false)
              == RNodeDisconnectOutcome(status: .idle, scheduleBackoff: true),
          "a clean drop is idle and reconnects with the backoff")
    check(outcome(error: true, afterFailure: false, retryScheduled: false)
              == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: true),
          "a drop with an error is failed and reconnects with the backoff")
    check(outcome(error: false, afterFailure: true, retryScheduled: false)
              == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: true),
          "dropped after a radio setup failure: stays failed, reconnects with the backoff")
    check(outcome(error: false, afterFailure: true, retryScheduled: true)
              == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: false),
          "dropped after a refused subscription: stays failed, keeps its 60 s retry")
    check(outcome(error: true, afterFailure: true, retryScheduled: true)
              == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: false),
          "an error on that drop changes neither")
}

// MARK: - After a failed setup

func testAfterFailedSetup() {
    check(RNodeSlotRules.failedSetupsBeforeStop == 3, "three failed setups in a row stop the tries")
    check(RNodeSlotRules.afterFailedSetup(failuresInRow: 1, appActive: true) == .backoff,
          "in front, a failed setup is tried again after the backoff")
    check(RNodeSlotRules.afterFailedSetup(failuresInRow: 1, appActive: false) == .reconnectNow,
          "in the background, a failed setup reconnects at once: no timer runs while iOS suspends the app")
    check(RNodeSlotRules.afterFailedSetup(failuresInRow: 2, appActive: false) == .reconnectNow,
          "so does the second")
    check(RNodeSlotRules.afterFailedSetup(failuresInRow: 3, appActive: false) == .stop,
          "the third in a row stops, in the background")
    check(RNodeSlotRules.afterFailedSetup(failuresInRow: 3, appActive: true) == .stop,
          "and in front")

    func outcome(_ action: RNodeFailedSetupAction) -> RNodeDisconnectOutcome {
        RNodeSlotRules.afterDisconnect(error: false, droppedAfterFailure: true, failureScheduledRetry: false, failedSetup: action)
    }
    check(outcome(.stop) == RNodeDisconnectOutcome(status: .notAnswering, scheduleBackoff: false),
          "stopped: shown as not answering, nothing scheduled", "\(outcome(.stop))")
    check(outcome(.reconnectNow) == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: false, reconnectNow: true),
          "reconnecting at once: failed, and no timer", "\(outcome(.reconnectNow))")
    check(outcome(.backoff) == RNodeDisconnectOutcome(status: .failed, scheduleBackoff: true),
          "in front: failed, and the backoff as before", "\(outcome(.backoff))")
}

func testRetryTimes() {
    var waits: [Int] = []
    var s = 1
    for _ in 0..<9 { waits.append(s); s = RNodeSlotRules.nextBackoff(after: s) }
    check(waits == [1, 2, 4, 8, 16, 32, 60, 60, 60], "the backoff doubles up to a minute", "\(waits)")
    check(RNodeSlotRules.unknownPeripheralRetrySeconds == 30, "an unknown peripheral is tried again after 30 s")
    check(RNodeSlotRules.subscribeFailedRetrySeconds == 60, "a refused subscription is tried again after 60 s")
}

// MARK: - The coordinator (source)

func sourceFile(_ components: [String]) throws -> String {
    let url = components.reduce(
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    ) { $0.appendingPathComponent($1) }
    return try String(contentsOf: url, encoding: .utf8)
}

/// The text of the first `func name(` up to the next member function or the
/// end of its type.
func body(_ source: String, _ name: String) -> String {
    guard let start = source.range(of: "func \(name)(") else { return "" }
    let rest = source[start.upperBound...]
    let ends = ["\n    func ", "\n    private func ", "\n}\n"].compactMap { rest.range(of: $0)?.lowerBound }
    return String(rest[..<(ends.min() ?? rest.endIndex)])
}

func testCoordinatorFollowsTheRules() {
    let coordinator: String
    do {
        coordinator = try sourceFile(["Retichat", "Services", "RNodeInterfaceCoordinator.swift"])
    } catch {
        check(false, "reads RNodeInterfaceCoordinator.swift", String(describing: error))
        return
    }

    let disconnect = body(coordinator, "handleDisconnect")
    check(disconnect.contains("RNodeSlotRules.afterDisconnect("), "handleDisconnect decides by the rules")
    check(!disconnect.contains("setStatus(.idle"), "handleDisconnect sets no status of its own")

    // Every link dropped after a failure goes through dropAfterFailure, which
    // marks it for handleDisconnect; stop() and stopSlot() drop the others,
    // flushPendingConnects a connection kept across a Bluetooth relaunch
    // that no slot wants (BluetoothRestorationTests.swift), pauseForBackground
    // every link when the RNodes are let go for the background, and
    // didConnect a connect that completes as they are.
    let drops = coordinator.components(separatedBy: "cancelPeripheralConnection(").count - 1
    check(drops == 6, "cancelPeripheralConnection only in stop, stopSlot, dropAfterFailure, for a kept stray and when let go for the background",
          "found \(drops)")
    check(body(coordinator, "pauseForBackground").contains("cancelPeripheralConnection("),
          "the RNodes let go for the background are dropped in pauseForBackground")
    check(body(coordinator, "flushPendingConnects").contains("cancelPeripheralConnection("),
          "the stray is dropped in flushPendingConnects")
    let drop = body(coordinator, "dropAfterFailure")
    check(drop.contains("slot.droppedAfterFailure = true"), "dropAfterFailure marks the slot")
    check(drop.contains("setStatus(.failed, for: slot.id)"), "dropAfterFailure shows failed")

    check(coordinator.contains("dropAfterFailure(slot: slot, peripheral: peripheral, retryAfter: RNodeSlotRules.subscribeFailedRetrySeconds)"),
          "a refused subscription retries after 60 s")
    let register = body(coordinator, "startRegisterInterface")
    check(register.components(separatedBy: "dropAfterFailure(slot:").count - 1 == 2,
          "a failed create and a failed configure drop the link as failures")
    check(body(coordinator, "connect").contains("slot.droppedAfterFailure = false"),
          "a new attempt starts unmarked")
    check(body(coordinator, "scheduleReconnect").contains("RNodeSlotRules.nextBackoff(after: slot.backoffSeconds)"),
          "the reconnect backoff is the rules'")

    check(register.contains("RNodeSlotRules.afterFailedSetup("), "a failed configure decides by the rules")
    check(register.contains("slot.failedSetupsInRow = 0"), "a successful setup sets the failures in a row back to 0")
    check(disconnect.contains("outcome.reconnectNow") && disconnect.contains("connect(slot: slot)"),
          "handleDisconnect reconnects at once when the rules say so")
    let opened = body(coordinator, "setAppActive")
    check(opened.contains("stoppedNotAnswering") && opened.contains("connect(slot: slot)"),
          "being opened tries a stopped RNode again")
    check(body(coordinator, "resumeAfterBackground").contains("slot.stoppedNotAnswering = false"),
          "so does linking again after being let go for the background")
    check(body(coordinator, "connect").contains("slot.failedSetupAction = nil"),
          "a new attempt starts without a failed-setup decision")
    check(body(coordinator, "scheduleReconnect").contains("!slot.stoppedNotAnswering"),
          "no timer reconnects a stopped RNode")

    let settings = (try? sourceFile(["Retichat", "Views", "Settings", "SettingsView.swift"])) ?? ""
    check(settings.contains("Text(\"Not answering: restart the RNode\")"),
          "Network Interfaces says to restart a stopped RNode")
    check(settings.contains("case .notAnswering:\n                return .retichatError"), "with a red dot")
    let app = (try? sourceFile(["Retichat", "RetichatApp.swift"])) ?? ""
    check(app.contains("RNodeInterfaceCoordinator.shared.setAppActive(phase == .active)"),
          "the app tells the coordinator whether it is in front")
}

@main
enum RNodeSlotRulesTests {
    static func main() {
        testAfterDisconnect()
        testAfterFailedSetup()
        testRetryTimes()
        testCoordinatorFollowsTheRules()

        if failures.isEmpty {
            print("all RNode slot rules tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
