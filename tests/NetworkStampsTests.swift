// NetworkStampsTests.swift
//
// Reticulum 1.6 nodes drop an announce or a path request without a network
// stamp and refuse a link request without one. The stack makes all three
// (Reticulum-rust src/network_stamps.rs, tested there against stock RNS). This
// file tests the app's part: who makes announce stamps, how the notification
// extension gets them, and that a Distro's announce waits for its stamp off the
// main thread.
//
// Run from the workspace root with:
//
//   swiftc -o /private/tmp/claude-501/network-stamps \
//     Retichat-ios/Retichat/Services/PendingNotification.swift \
//     Retichat-ios/Retichat/Bridge/LxmfFields.swift \
//     Retichat-ios/tests/NetworkStampsTests.swift && \
//     /private/tmp/claude-501/network-stamps
//
// The copy into the App Group runs for real, on scratch directories. The rest
// needs UIKit and the FFI, so it is asserted on the source, as in
// NSERatchetMirrorTests.swift.

import Foundation

nonisolated(unsafe) var failures: [String] = []

func check(_ ok: Bool, _ what: String) {
    if !ok { failures.append(what); print("FAIL: \(what)") }
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func source(_ path: String) -> String {
    guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else {
        check(false, "source \(path) is readable")
        return ""
    }
    return text
}

/// The text from `start` to the next `end`, or nothing.
func part(_ text: String, from start: String, to end: String) -> String {
    guard let from = text.range(of: start),
          let to = text.range(of: end, range: from.upperBound..<text.endIndex) else {
        check(false, "\(start) ... \(end) is in the source")
        return ""
    }
    return String(text[from.lowerBound..<to.lowerBound])
}

/// Whether `text` holds all of `needles`, in this order.
func inOrder(_ text: String, _ needles: String...) -> Bool {
    var at = text.startIndex
    for needle in needles {
        guard let found = text.range(of: needle, range: at..<text.endIndex) else { return false }
        at = found.upperBound
    }
    return true
}

func testTheExtensionGetsTheStampsTheAppMade() {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("network-stamps-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    let (app, nse) = (base.appendingPathComponent("app"), base.appendingPathComponent("nse"))
    let (appStamps, nseStamps) = (app.appendingPathComponent("stamps"), nse.appendingPathComponent("stamps"))
    for dir in [appStamps, nseStamps] { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    try? Data([1]).write(to: appStamps.appendingPathComponent("new.dstamp"))
    try? Data([2]).write(to: appStamps.appendingPathComponent("there.dstamp"))
    try? Data([2]).write(to: nseStamps.appendingPathComponent("there.dstamp"))
    try? Data([3]).write(to: appStamps.appendingPathComponent("half.77.tmp"))

    PendingNotification.syncStorageToAppGroup(from: app.path, to: nse.path)

    let copied = ((try? fm.contentsOfDirectory(atPath: nseStamps.path)) ?? []).sorted()
    check(copied == ["new.dstamp", "there.dstamp"], "the stamps, and not a file still being written (\(copied))")
    check((try? Data(contentsOf: nseStamps.appendingPathComponent("new.dstamp"))) == Data([1]), "as the app wrote them")

    // A start before the first stamp is made has no stamps folder.
    PendingNotification.syncStorageToAppGroup(from: base.appendingPathComponent("none").path, to: nse.path)
    check(((try? fm.contentsOfDirectory(atPath: nseStamps.path)) ?? []).count == 2, "a copy from nothing takes nothing away")
}

func testTheAppMakesAnnounceStampsAndTheExtensionDoesNot() {
    let client = source("Retichat/Services/LxmfClient.swift")
    check(client.contains("var makesAnnounceStamps: Bool = true"), "a stack makes them unless it is told otherwise")
    let start = part(client, from: "static func start(config: LxmfClientConfig)", to: "\n    }\n")
    check(inOrder(start, "retichat_use_network_stamps(config.makesAnnounceStamps ? 1 : 0)", "lxmf_client_start_with_ratchets("),
          "said before the stack starts, so its first packet is stamped")

    let nse = part(source("NotificationService/NotificationService.swift"), from: "private func startStack()", to: "LxmfClient.start(config: config)")
    check(nse.contains("makesAnnounceStamps: false"), "the extension has no seconds to spare for one")
    let repo = part(source("Retichat/Services/ChatRepository.swift"), from: "func continueStartService(", to: "LxmfClient.start(config: config)")
    check(!repo.contains("makesAnnounceStamps"), "the app takes the default")

    check(source("Retichat/Bridge/CRetichatFFI.h").contains("void retichat_use_network_stamps(int32_t make_announce_stamps);"), "the header declares it")
    let ffi = part(source("rust/retichat-ffi/src/lib.rs"), from: "pub extern \"C\" fn retichat_use_network_stamps(make_announce_stamps: i32)", to: "\n}\n")
    check(ffi.contains("if make_announce_stamps != 0 { Stamping::All } else { Stamping::KeptAnnounces }"), "1 makes announce stamps, 0 uses those kept")
}

func testTheDistrosAnnounceWaitsForItsStampOffTheMainThread() {
    let distro = source("Retichat/Services/RfedDistroClient.swift")
    let publish = part(distro, from: "private func publishAnnounce(", to: "/distro/announce")
    check(inOrder(publish, "await Task.detached", "RfedProtocol.distroAnnounce(", "}.value", "guard isCurrent(k)"),
          "made on another thread, and dropped if the Distro changed meanwhile")
    check(distro.contains("\"rfed_distro_announced_stamped_\\(node)\""),
          "each node is owed a new announce: the one it holds from an older version has no stamp")
}

func testNothingElseWaitsForTheStamp() {
    // What a hello says is worked off in order, the Distro's announce before
    // the messages to pull. Those must not wait for the stamp.
    let distro = source("Retichat/Services/RfedDistroClient.swift")
    for (start, end) in [("    func atHello(", "\n    }\n"), ("    private func register(", "\n    }\n")] {
        let caller = part(distro, from: start, to: end)
        check(caller.contains("await announceWithoutWaiting(k, at: node)") && !caller.contains("publishAnnounce(k"),
              "\(start.trimmingCharacters(in: .whitespaces)) goes on without it")
    }
    let helper = part(distro, from: "private func announceWithoutWaiting(", to: "\n    }\n")
    check(inOrder(helper, "guard RfedProtocol.distroAnnounceWaits(distro: k.handle) else { return await publishAnnounce(k, at: node) }",
                  "republishAnnounce()", "return true"),
          "with no stamp yet the announce goes by itself")
}

@main
enum NetworkStampsTests {
    static func main() {
        testTheExtensionGetsTheStampsTheAppMade()
        testTheAppMakesAnnounceStampsAndTheExtensionDoesNot()
        testTheDistrosAnnounceWaitsForItsStampOffTheMainThread()
        testNothingElseWaitsForTheStamp()
        print(failures.isEmpty ? "all network stamp tests passed" : "\n\(failures.count) failure(s)")
        exit(failures.isEmpty ? 0 : 1)
    }
}
