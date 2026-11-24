//
//  MeshWake.swift
//  Retichat
//
//  This device's own wake address, so RFed can wake it over the mesh as well
//  as through APNs (James, 2026-10-23: "have rfed send the notify ping
//  directly to the requesting device as well. Then RTNode would be able to
//  push those notifications to wake Retichat at low power").
//
//  RFed-spec-next RFed.md §6.5: with a mesh radio set up (a saved, enabled
//  RNode or the Nearby RTNode switch on) the device hosts its wake address,
//  `rfed.notify` under its alias (RfedNotifyRegistrar), and registers a
//  relay with no bridge. A wake reaches it as one packet, encrypted to the
//  alias, over whatever reaches the device: through a Bluetooth RTNode or
//  RNode it wakes a suspended Retichat, or relaunches it
//  (BluetoothRestoration.swift), with no internet needed; APNs cannot reach a
//  phone without it. The app collects as for a push (RfedCollect). The wake
//  names its message, and the message's notification is posted under that id
//  (NotificationIds), so a push for it as well makes no second one. Over
//  Wi-Fi or cellular a suspended app's sockets are down, so the wake could
//  not arrive: the device hosts no wake address then.
//
//  Pure (no FFI, no UIKit), so tests/MeshWakeTests.swift can check it.
//

import Foundation

nonisolated enum MeshWake {
    /// Posted, on a Transport thread, for each wake that reaches this
    /// device's `rfed.notify`; `userInfo[payloadKey]` is the payload.
    static let received = Notification.Name("MeshWake.received")
    static let payloadKey = "payload"

    /// Whether the device hosts its own relay and registers it with RFed.
    static func wanted(savedRNode: Bool, rtnodeSwitchOn: Bool) -> Bool {
        savedRNode || rtnodeSwitchOn
    }

    /// What a wake says (§6.3), opened with the alias (app-links
    /// rfed_app::open_wake): the node that woke, the message, the channel for
    /// a channel's post, and whether the node is this device's home or backup
    /// node, the only wakes it acts on.
    struct Wake: Equatable {
        var node: Data
        var message: Data?
        var channel: Data?
        var namesHome: Bool
    }

    /// The wake in `opened`, the JSON open_wake gives: nil for one that did
    /// not open, as for a packet that is no wake.
    static func parse(_ opened: String) -> Wake? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(opened.utf8))) as? [String: Any],
              object["ok"] as? Bool == true,
              let node = (object["node"] as? String).flatMap(bytes(hex:)), node.count == 16 else { return nil }
        let message = (object["message"] as? String).flatMap(bytes(hex:))
        let channel = (object["channel"] as? String).flatMap(bytes(hex:)).flatMap { $0.count == 16 ? $0 : nil }
        return Wake(node: node, message: message, channel: channel, namesHome: object["names_home"] as? Bool ?? false)
    }

    private static func bytes(hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(decoding: chars[i..<(i + 2)], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }
}
