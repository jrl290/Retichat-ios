//
//  RNodeSlotRules.swift
//  Retichat
//
//  The retry and status rules RNodeInterfaceCoordinator follows for a saved
//  RNode's link. Pure (no CoreBluetooth, no FFI), so
//  tests/RNodeSlotRulesTests.swift can check them.
//

import Foundation

/// Public per-slot lifecycle state, used by the Settings UI to render the
/// row's status indicator. Follows the project-wide convention:
///   - .idle:        grey  (after reset / before first try)
///   - .connecting,
///     .configuring: yellow (in-progress)
///   - .ready:       green  (configured and operational)
///   - .failed:      red    (attempt made and failed)
///   - .notAnswering: red, with "Not answering: restart the RNode"
///                   (stopped after failed setups, until the app is opened)
enum RNodeSlotStatus: Equatable {
    case idle
    case connecting
    case configuring
    case ready
    case failed
    case notAnswering
}

/// What a slot shows after its link drops, and whether the drop schedules
/// the backoff reconnect or reconnects at once.
struct RNodeDisconnectOutcome: Equatable {
    let status: RNodeSlotStatus
    let scheduleBackoff: Bool
    var reconnectNow: Bool = false
}

/// What follows a failed setup of a connected RNode: it did not identify
/// itself, or its radio settings did not validate.
enum RNodeFailedSetupAction: Equatable {
    /// Ask iOS to connect again at once. A pending connect needs no timer,
    /// and iOS wakes the app when it completes, also in the background,
    /// where a timer does not run while iOS suspends the app.
    case reconnectNow
    /// Try again after the backoff, as after any other drop.
    case backoff
    /// Stop, show the RNode as not answering, and try again when the app
    /// is opened.
    case stop
}

enum RNodeSlotRules {
    /// Failed setups in a row after which the coordinator stops trying.
    static let failedSetupsBeforeStop = 3

    /// After the `failuresInRow`th failed setup in a row: stop after three,
    /// otherwise reconnect at once in the background and back off in front.
    static func afterFailedSetup(failuresInRow: Int, appActive: Bool) -> RNodeFailedSetupAction {
        if failuresInRow >= failedSetupsBeforeStop { return .stop }
        return appActive ? .backoff : .reconnectNow
    }

    /// A saved peripheral the system does not know (re-pair via Scan & Pair).
    static let unknownPeripheralRetrySeconds = 30

    /// The TX subscription was refused, most often an unpaired radio: back
    /// off hard rather than hammer Bluetooth.
    static let subscribeFailedRetrySeconds = 60

    /// The next reconnect wait after one of `seconds`: doubling, up to a minute.
    static func nextBackoff(after seconds: Int) -> Int { min(seconds * 2, 60) }

    /// The link dropped (didDisconnectPeripheral). `droppedAfterFailure`: the
    /// coordinator cancelled it because something failed, and has shown
    /// .failed; the drop keeps that rather than show .idle (CoreBluetooth
    /// reports a cancelled connection without an error). `failureScheduledRetry`:
    /// that failure chose its own retry (60 s after a refused subscription),
    /// which the backoff must not replace. `failedSetup`: the failure was a
    /// failed setup, and this is what follows it.
    static func afterDisconnect(error: Bool, droppedAfterFailure: Bool, failureScheduledRetry: Bool,
                                failedSetup: RNodeFailedSetupAction? = nil) -> RNodeDisconnectOutcome {
        switch failedSetup {
        case .stop?:
            return RNodeDisconnectOutcome(status: .notAnswering, scheduleBackoff: false)
        case .reconnectNow?:
            return RNodeDisconnectOutcome(status: .failed, scheduleBackoff: false, reconnectNow: true)
        case .backoff?, nil:
            break
        }
        if droppedAfterFailure {
            return RNodeDisconnectOutcome(status: .failed, scheduleBackoff: !failureScheduledRetry)
        }
        return RNodeDisconnectOutcome(status: error ? .failed : .idle, scheduleBackoff: true)
    }
}
