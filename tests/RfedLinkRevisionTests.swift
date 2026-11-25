// RfedLinkRevisionTests.swift
//
// rfed.link on iOS. Begun for the 2026-11-13 revision of rfed.link
// (RFed-spec/Link.md), as a port of Retichat-android's RfedLinkTest; since the
// move to RFed's standard, version 3 (RFed-spec-next RFed.md, 6f0ebd3), it
// pins that standard's forms.
//
// Run with:
//
//     swift Retichat-ios/tests/RfedLinkRevisionTests.swift
//
// Exits with status 0 on success, 1 on any failure.
//
// What it covers
// ──────────────
//   1. The pushes (§3.4): `/channel/delivery` and `/lxmf/delivery` are set up
//      before the link exists, and each goes to its taker. Each new link says
//      the hello (§3.1, §3.2), which replaced the per-channel stream open and
//      its fourth element for a version-2 node (`channelStreamBind`, gone);
//      a node that announces an old version is not used (§11.1).
//   2. LXMF propagation on rfed.link (§8): the router's carrier is app-links'
//      (retichat_rfed_set_carrier), set when the link is set up and on every
//      ACTIVE edge, at the cost LXMF's announce asks less its flexibility,
//      only for the node this device propagates through; until that
//      announce is heard no carrier is set, and its arrival sets it. No
//      identity of lxmf.propagation is waited for. (The Swift carrier
//      callback, every request sent on rfed.link and answered once, is gone:
//      the carrier itself is in Rust.)
//   3. The distro outbox follows the propagation onto rfed.link: a Distro
//      Sync message goes as `/distro/sync` (§5.5), any other upload as
//      `/propagation/upload` carrying it as a bin (§8), `[true]` is the
//      proof, a loss keeps the link.
// The wiring needs the FFI and the stack, so it is pinned on the source.

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL"): \(what)")
    if !ok { failures += 1 }
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func read(_ path: String) -> String {
    (try? String(contentsOf: here.appendingPathComponent("../\(path)"), encoding: .utf8)) ?? ""
}
func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }

let channel = read("Retichat/Services/RfedChannelClient.swift")
let link = read("Retichat/Services/RfedLink.swift")
let repository = read("Retichat/Services/ChatRepository.swift")
let outbox = read("Retichat/Services/DistroOutboxRuntime.swift")
let header = read("Retichat/Bridge/CRetichatFFI.h")
let lxmf = read("Retichat/Services/LxmfClient.swift")

// 1. The pushes, and the hello on each new link.
check(link.contains("nonisolated static let pushChannelDelivery = \"/channel/delivery\"")
          && link.contains("nonisolated static let pushLxmf = \"/lxmf/delivery\""),
      "the two push names (§3.4)")
let ensureBody = link.components(separatedBy: "func ensure(nodeHex: String) -> Data? {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
check(ensureBody.contains("paths: [Self.pushChannelDelivery, Self.pushLxmf]"),
      "both pushes are set up before the link exists")
check(channel.contains("RfedLink.setPushHandler(path: RfedLink.pushChannelDelivery) { [weak self] data in\n            self?.onRfedBlob(data) ?? false")
          && repository.contains("RfedLink.setPushHandler(path: RfedLink.pushLxmf) { [weak self] data in\n            self?.onLxmfPush(data) ?? false"),
      "the channel push goes to the channel client, the LXMF push to the repository")
check(link.contains("guard let handler = pushHandlers.get(path) else {") && link.contains("return handler(data)"),
      "a push with no taker is refused, not taken")
// (A doc comment above decodePullResponse still names the stream open; only
// a request on it would be the old form.)
check(!link.contains("\"/delivery\"") && !channel.contains("\"/channel/stream/open\"")
          && !channel.contains("channelStreamBind") && !channel.contains("RfedLink.protocolVersion("),
      "no old push name, no stream open, no announced protocol version asked")
check(ensureBody.contains("guard !Self.announcesOldVersion(nodeHex: node) else {\n            oldVersion(node: node)\n            return nil"),
      "a node that announces an old version is not used (§11.1)")
// Since stage 7 (backup, §7.3) the hello is as RfedBackup wants it at that node:
// active, or silent at the backup node while the backup is not activated.
check(ensureBody.contains("applyHello(node: node, dest: dest)")
          && link.contains("RfedProtocol.setHello(nodeLink: dest, active: hello.active, since: hello.since) { json in"),
      "each new link says the hello (§3.1)")

// 2. LXMF propagation on rfed.link.
check(header.contains("int32_t retichat_rfed_set_carrier(uint64_t client, const uint8_t *node_identity, uint32_t len, uint32_t stamp_cost);")
          && header.contains("int32_t retichat_rfed_on_propagation_heard(")
          && !header.contains("lxmf_client_sync_rfed_carrier(") && !header.contains("lxmf_propagation_carrier_complete(")
          && !header.contains("lxmf_rfed_node_protocol_version("),
      "the C API is declared, and the old carrier calls are gone")
check(lxmf.contains("return retichat_rfed_set_carrier(handle, p, UInt32(nodeIdentity.count), stampCost) == 1")
          && lxmf.contains("guard let nodeIdentity else { return retichat_rfed_set_carrier(handle, nil, 0, 0) == 1 }"),
      "the router's carrier is set, or taken away, through app-links")
check(ensureBody.contains("RfedPropagationCarrier.shared.sync(nodeHex: node)"), "the carrier is synced when the link is set up")
let onStatus = link.components(separatedBy: "private func onStatus(node: String, status: UInt8) {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
let syncAt = onStatus.range(of: "RfedPropagationCarrier.shared.sync(nodeHex: node)")
let bindersAt = onStatus.range(of: "binders[owner]?(node)")
check(syncAt != nil && bindersAt != nil && syncAt!.lowerBound < bindersAt!.lowerBound,
      "each ACTIVE edge syncs the carrier before the binders run")
let sync = link.components(separatedBy: "func sync(nodeHex: String, client given: LxmfClient? = nil) -> Bool {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
check(sync.contains("if let known, !(known.heard && !known.usable), let asks = known.lxmfAsks {")
          && sync.contains("client.setRfedCarrier(nodeIdentity: cost != nil ? identity : nil, stampCost: cost ?? 0)"),
      "the carrier is set at what LXMF's announce asks less its flexibility, and not for an old-version node")
check(sync.contains("_ = RetichatBridge.shared.transportRequestPath(destHash: propagation)")
          && link.contains("RfedProtocol.onPropagationHeard { node in\n            Task { @MainActor in RfedPropagationCarrier.shared.sync(nodeHex: node) }"),
      "until LXMF's terms are heard no carrier is set: the path is asked for, and the announce's arrival sets it")
check(!link.contains("rfedCarrierRequest") && !link.contains("RfedPropagationCarrier.complete("),
      "no Swift carrier callback: the carrier's requests are app-links'")
check(sync.contains("guard node == RfedLink.normal(UserPreferences.shared.rfedNodeInUse),"),
      "only the node this device propagates through decides the carrier, never a channel's node")
let polling = repository.components(separatedBy: "private func startPropagationPolling() {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
let carrierAt = polling.range(of: "RfedPropagationCarrier.shared.sync(nodeHex: prefs.effectiveRfedNodeIdentityHash, client: client)")
let nodeAt = polling.range(of: "_ = client.setPropagationNode(nodeHash: nodeHash)")
check(carrierAt != nil && nodeAt != nil && carrierAt!.lowerBound < nodeAt!.lowerBound,
      "at start the carrier is synced before the router is given its node, so no lxmf.propagation link opens")
check(repository.contains("if RfedPropagationCarrier.shared.carries(nodeHash) { return nodeHash }"),
      "on rfed.link no identity of lxmf.propagation is waited for")
let poll = repository.components(separatedBy: "func pollPropagationNode(force: Bool = false) {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
check(poll.contains("if RfedPropagationCarrier.shared.carries(nodeHash) {\n            Task { _ = await self.syncPropagationNode() }"),
      "a casual sync on rfed.link holds the link too")

// 3. The distro outbox.
check(outbox.contains("if let rfed = carrier() { return uploadOnRfedLink(rfed, upload: upload, sink: sink) }"),
      "an owed upload goes on rfed.link while it carries the propagation")
let upload = outbox.components(separatedBy: "private func uploadOnRfedLink(").dropFirst().first?
    .components(separatedBy: "/// RNS's link MDU").first ?? ""
check(upload.contains("guard let link = bridge.propagationLink(node: rfed.dest), link.active else {"), "only on an ACTIVE link")
check(upload.contains("let path = sync ? \"/distro/sync\" : \"/propagation/upload\"")
          && upload.contains("let payload = sync ? upload : RfedChannelClient.msgpackBin(upload)")
          && upload.contains("RfedLink.shared.request(nodeHex: rfed.node, path: path, payload: payload)"),
      "a Distro Sync message as /distro/sync, any other upload as a /propagation/upload request carrying it as a bin")
check(upload.contains("let verdict = RfedProtocol.accepted(path, answer)")
          && upload.contains("if verdict.ok {\n                sink.proved()"), "[true] is the proof")
check(upload.contains("sink.lost()") && !upload.contains("teardown") && !upload.contains("closeAppLink"),
      "a loss keeps the link")
check(outbox.contains("PropagationLinkTarget.set(node: port.linkDest(), outbox: outbox)"),
      "the link events followed are the uploads' link's")
check(link.contains("DistroOutboxRuntime.linkChanged()"), "when the propagation's link changes, the outbox follows")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
