// MeshWakeTests.swift
//
// This device as its own RFed Notify relay, so RFed can wake it over the
// mesh (James, 2026-10-23: "have rfed send the notify ping directly to the
// requesting device as well. Then RTNode would be able to push those
// notifications to wake Retichat at low power"; then "build the direct mesh
// wake in Retichat for iOS first"). RFed already wakes every relay a device
// registers, a self-hosted one included (RFed-rust notify/rns.rs
// remember_self_hosted_relay); the app did not host one.
//
// Since the move to RFed's version 3 (6f0ebd3; RFed-spec-next RFed.md §6.5):
// the device hosts its wake address, `rfed.notify` under its alias (app-links
// host_wake, which proves every packet that reaches it), and its relay with
// no bridge is a row the home node's hello lists (§6.2); a wake is opened
// with the alias to JSON (app-links open_wake), and the device acts only on
// one that names its node (§6.3), collecting by the hello (RfedCollect).
//
// Run from the workspace root with:
//
//   swiftc -o /private/tmp/claude-501/mesh-wake \
//     Retichat-ios/Retichat/Services/MeshWake.swift \
//     Retichat-ios/tests/MeshWakeTests.swift && \
//     /private/tmp/claude-501/mesh-wake
//
// The rules are pure; the FFI, app-links, the registrar, the stack and the app
// delegate are asserted on their source, like BluetoothRestorationTests.swift.
// app-links is read beside Retichat-ios (../app-links), as retichat-ffi's
// Cargo.toml finds it.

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

func testWanted() {
    check(!MeshWake.wanted(savedRNode: false, rtnodeSwitchOn: false),
          "no Bluetooth radio: no relay of its own (APNs only)")
    check(MeshWake.wanted(savedRNode: true, rtnodeSwitchOn: false), "an enabled saved RNode: hosted")
    check(MeshWake.wanted(savedRNode: false, rtnodeSwitchOn: true), "the Nearby RTNode switch on: hosted")
    check(MeshWake.wanted(savedRNode: true, rtnodeSwitchOn: true), "and with both")
}

func hash(_ byte: UInt8) -> Data { Data(repeating: byte, count: 16) }

/// A wake as app-links' open_wake gives it, opened with the alias
/// (rfed_app::wake_json; RFed-spec-next RFed.md §6.3): {"ok", "node",
/// "message", "channel", "names_home"}, bytes as hex. Until the move to
/// version 3 (6f0ebd3) the wake was RFed's msgpack map (receiver, sender,
/// channel, message), read here.
func opened(_ fields: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
}
func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

func testParse() {
    let node = hash(0x11), channel = hash(0x33), message = Data(repeating: 0x44, count: 32)
    func wake(_ change: (inout [String: Any]) -> Void = { _ in }) -> String {
        var fields: [String: Any] = ["ok": true, "node": hex(node), "message": hex(message),
                                     "channel": NSNull(), "names_home": true]
        change(&fields)
        return opened(fields)
    }

    check(MeshWake.parse(wake()) == MeshWake.Wake(node: node, message: message, channel: nil, namesHome: true),
          "an LXMF wake: the node that woke and the message it names, from this device's node")
    check(MeshWake.parse(wake { $0["channel"] = hex(channel) })?.channel == channel, "a channel wake names its channel")
    check(MeshWake.parse(wake { $0["names_home"] = false })?.namesHome == false,
          "a wake from a node this device does not use says so")
    check(MeshWake.parse(wake { $0["names_home"] = nil })?.namesHome == false, "no names_home reads as not this device's node")
    check(MeshWake.parse(wake { $0["node"] = hex(node).uppercased() })?.node == node, "hex in either case")
    check(MeshWake.parse(wake { $0["message"] = nil })?.message == nil, "a wake that names no message still goes on")
    check(MeshWake.parse(wake { $0["channel"] = hex(Data(repeating: 3, count: 8)) })?.channel == nil,
          "a channel that is not 16 bytes is left out, and the wake goes on")

    check(MeshWake.parse(opened(["ok": false])) == nil, "a packet that did not open with the alias: dropped")
    check(MeshWake.parse(wake { $0["ok"] = nil }) == nil, "no ok: dropped")
    check(MeshWake.parse(wake { $0["node"] = nil }) == nil, "no node: dropped")
    check(MeshWake.parse(wake { $0["node"] = hex(Data(repeating: 1, count: 8)) }) == nil, "a node that is not 16 bytes: dropped")
    check(MeshWake.parse(wake { $0["node"] = String(repeating: "zz", count: 16) }) == nil, "a node that is not hex: dropped")
    check(MeshWake.parse(wake { $0["node"] = String(hex(node).dropLast()) }) == nil, "an odd number of hex digits: dropped")
    check(MeshWake.parse("") == nil, "empty: dropped")
    check(MeshWake.parse("not json") == nil, "not JSON: dropped")
    check(MeshWake.parse("[1, 2, 3]") == nil, "not an object: dropped")
}

// MARK: - The source

func sourceFile(_ components: [String]) -> String? {
    let url = components.reduce(
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    ) { $0.appendingPathComponent($1) }
    do {
        return try String(contentsOf: url, encoding: .utf8)
    } catch {
        check(false, "reads \(components.joined(separator: "/"))", String(describing: error))
        return nil
    }
}

/// From `marker` up to the next member function or the end of its type.
func member(_ source: String, _ marker: String) -> String {
    guard let start = source.range(of: marker) else { return "" }
    let rest = source[start.upperBound...]
    let ends = ["\n    func ", "\n    private func ", "\n    @MainActor func ", "\n    @MainActor\n", "\n}\n",
                "\n#[no_mangle]", "\n#[cfg(test)]"]
        .compactMap { rest.range(of: $0)?.lowerBound }
    return String(rest[..<(ends.min() ?? rest.endIndex)])
}

func ordered(_ text: String, _ needles: [String]) -> Bool {
    var from = text.startIndex
    for needle in needles {
        guard let r = text.range(of: needle, range: from..<text.endIndex) else { return false }
        from = r.upperBound
    }
    return true
}

func testFFI() {
    guard let ffi = sourceFile(["rust", "retichat-ffi", "src", "rfed.rs"]),
          let header = sourceFile(["Retichat", "Bridge", "CRetichatFFI.h"]),
          let rfedProtocol = sourceFile(["Retichat", "Services", "RfedProtocol.swift"]),
          let appLinks = sourceFile(["..", "app-links", "src", "rfed.rs"]) else { return }

    // §6.5: "The device sets its wake address to prove all".
    let hold = member(appLinks, "pub fn host_wake_address(")
    check(ordered(hold, ["AppLinks::hold_address(", "identity: alias.clone()", "app_name: APP_NAME.to_owned()",
                         "aspects: vec![WAKE_ASPECT.to_owned()]", "accepts_links: false",
                         "on_wake(Wake::read(plaintext));", "true"])
              && appLinks.contains("pub const APP_NAME: &str = \"rfed\";")
              && appLinks.contains("pub const WAKE_ASPECT: &str = \"notify\";"),
          "app-links: the wake address is rfed.notify under the alias; every packet that reaches it is proved and read as a wake")
    check(member(ffi, "pub extern \"C\" fn retichat_rfed_host_wake(")
              .contains("rfed_app::host_wake(&alias, addresses(home, home_len), json_callback(callback, context))"),
          "FFI: hosted through app-links, each wake to the callback as the JSON open_wake gives")
    check(member(ffi, "pub extern \"C\" fn retichat_rfed_announce_wake(").contains("AppLinks::announce_held(&address, None, &names)"),
          "FFI: announced with no app_data (DESIGN_PRINCIPLES §9)")
    check(header.contains("int32_t retichat_rfed_host_wake(") && header.contains("int32_t retichat_rfed_announce_wake("),
          "header: both declared")
    check(rfedProtocol.contains("retichat_rfed_host_wake(") && rfedProtocol.contains("retichat_rfed_announce_wake("),
          "RfedProtocol: hostWake and announceWake call them")
}

func testRegistrar() {
    guard let registrar = sourceFile(["Retichat", "Services", "RfedNotifyRegistrar.swift"]),
          let client = sourceFile(["Retichat", "Services", "RfedChannelClient.swift"]) else { return }
    let host = member(registrar, "func hostWake(")
    check(ordered(host, ["guard hostedWake == nil, aliasHandle != 0 else { return }",
                         "RfedProtocol.hostWake(alias: aliasHandle, home: home, { json in",
                         "NotificationCenter.default.post(name: MeshWake.received, object: nil, userInfo: [MeshWake.payloadKey: json])",
                         "hostedWake = wakeAddress"]),
          "registrar: hosted once a run under the alias, each wake opened and posted as MeshWake.received")
    check(ordered(host, ["prefs.meshWakeAnnouncedAt", ">= 24 * 3600", "RfedProtocol.announceWake(alias: aliasHandle, interfaces: nil)"]),
          "registrar: announced when it has not been in the last day, and at no other time (§6.5)")
    check(member(registrar, "func relays(").contains("if hostedWake != nil { rows.append([wake, NSNull()]) }"),
          "registrar: while hosted, a relay with no bridge is one of this device's rows for the hello's differences")
    check(host.contains("if !listed { Task { await registerRelay(node: node, bridge: nil) } }"),
          "registrar: registered at once when the node's hello is in and did not list it")
    let atHello = member(registrar, "func atHello(")
    check(atHello.contains("\"path\": \"/notify/unregister\", \"wake_address\": wake,")
              && atHello.contains("await registerRelay(node: node, bridge: bridge.flatMap { Data(hexString: $0) })")
              && member(registrar, "private func registerRelay(").contains("\"path\": \"/notify/register\", \"alias_key\": aliasKey.hexString,"),
          "registrar: registered and removed as the hello's differences say (§6.2)")
    check(member(registrar, "func deregisterFrom(").contains("RfedProtocol.request([\"path\": \"/forget\"])"),
          "registrar: a node given up is told /forget, which ends its relays too (§3.6)")
    // James, 2026-11-05: channel wakes follow each channel's push toggle (a
    // private channel is sometimes a group chat). Since 6f0ebd3 that is the
    // channel subscription's wake flag (§4.1), not a relay per channel.
    check(client.contains(".map { [Self.normalizedHex($0.id), UserPreferences.shared.isChannelPushEnabled($0.id)] }")
              && member(client, "func enableChannelPush(").contains("setWakeFlag(channelHashHex: channelHashHex)")
              && member(client, "func disableChannelPush(").contains("setWakeFlag(channelHashHex: channelHashHex)"),
          "channels: the wake flag is each channel's push toggle, and the toggle sets it")
}

func testStack() {
    guard let repo = sourceFile(["Retichat", "Services", "ChatRepository.swift"]) else { return }
    let finish = member(repo, "private func finishStartService(")
    check(ordered(finish, ["publishClient.publish(refreshSecs:", "setUpMeshWake(client: client)",
                           "RTNodeBluetoothCoordinator.shared.start("]),
          "stack: hosted after the lxmf.delivery publish, before the RTNode starts (its up-edge announces it)")
    let setUp = member(repo, "private func setUpMeshWake(")
    check(setUp.contains("MeshWake.wanted(savedRNode: hasEnabledRNode, rtnodeSwitchOn: prefs.rtnodeBluetoothEnabled)"),
          "stack: only with a Bluetooth radio configured")
    check(ordered(setUp, ["guard MeshWake.wanted(", "else { return }", "RfedNotifyRegistrar.shared.hostWake()"]),
          "stack: with one, the wake address is hosted")
    check(!setUp.contains("unregister"),
          "stack: with no radio it hosts none, and the home node's hello removes the relay with no bridge it still lists")
    let stop = member(repo, "func stopService(")
    check(ordered(stop, ["RfedNotifyRegistrar.shared.stackStopped()", "client?.shutdown()"]),
          "stack: the wake address goes with the stack")
}

func testAppDelegate() {
    guard let app = sourceFile(["Retichat", "RetichatApp.swift"]) else { return }
    let launch = member(app, "didFinishLaunchingWithOptions launchOptions:")
    check(ordered(launch, ["forName: MeshWake.received", "note.userInfo?[MeshWake.payloadKey] as? String",
                           "MeshWake.parse(opened)", "guard wake.namesHome else {",
                           "if let channel = wake.channel", "self.channelClient.hasChannel(channelHashHex:",
                           "not a channel here: ignored", "self.collector.request(why: \"a wake for channel",
                           "self.collector.request(why: \"a wake for message"]),
          "app: a mesh wake that names this device's node collects in order, a channel wake for a channel here")
    // James, 2026-11-05: "distro and propagation should be first", and "if a
    // Channel is registered as a notify, it should be pulled". Since 6f0ebd3
    // the collection is the home node's hello, and its run is in that order.
    guard let rfedCollect = sourceFile(["Retichat", "Services", "RfedCollect.swift"]),
          let hello = sourceFile(["Retichat", "Services", "RfedHello.swift"]) else { return }
    check(member(rfedCollect, "private func collect(why:").contains("await RfedHello.shared.collect(nodeHex: node)")
              && ordered(member(hello, "private func run(node:"),
                         ["RfedDistroClient.shared.pull()", "repository.syncPropagationNode()",
                          "guard !slow || UserPreferences.shared.isChannelPushEnabled(channel) else { continue }",
                          "channels.pullListed(channelHex: channel)"]),
          "collect: the hello's run, the distro queue, then propagation, then the channels (with push on, over a slow route)")
    check(launch.contains("repository.collectAll = { [weak self] why in self?.collector.request(why: why) }"),
          "app: the 6-hour check collects too (a link opened for requests says the hello itself)")
    let push = member(app, "didReceiveRemoteNotification userInfo:")
    check(push.contains("self.collectAfterWake(isActive: isActive)"), "app: the push path shares it")
    let collect = member(app, "private func collectAfterWake(")
    check(collect.contains("RfedDistroClient.shared.pull()") && collect.contains("pollPropagationNode(force: true)")
              && collect.contains("beginBackgroundExecution(repository: repository, forcePoll: true)"),
          "app: the distro pull, a propagation sync, and background time when not active")
}

@main
enum MeshWakeTests {
    static func main() {
        testWanted()
        testParse()
        testFFI()
        testRegistrar()
        testStack()
        testAppDelegate()

        if failures.isEmpty {
            print("all mesh wake tests passed")
            exit(0)
        } else {
            print("\n\(failures.count) failure(s)")
            exit(1)
        }
    }
}
