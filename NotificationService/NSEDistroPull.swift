import Foundation

// MARK: - Distro pull for a push (2026-09-26)
//
// RFed pushes a device for a distro message the way it pushes for a message
// to the device's own address (RFed SPEC §17.3), but a distro message is not
// in the propagation node's store: it waits in RFed's deferred queue, and only
// /distro/pull on the node's rfed.link hands it over (until 2026-10-18:
// /rfed/pull on rfed.distro.register; RFed-spec Link.md). Until 2026-09-26 the NSE
// only synced from the propagation node, found nothing, and suppressed the
// notification: a distro message showed no push on iOS.
//
// The pull drains RFed's queue, so every blob is saved in the App Group for
// the app before anything else (RfedDistroClient.importNSEBlobs ingests them
// as a pull of its own: dedupe, sent copies and transfers are decided there).
// The NSE unwraps them only to show the newest.

enum NSEDistroPull {

    /// A distro message to show.
    struct Shown {
        let senderHash: String
        let title: String
        let content: String
        let timestamp: Double
        /// The sender's 0xD1 and the signature result that decides whether
        /// the title may use it (DISPLAY_NAMES.md §5.2).
        let displayName: DisplayNames.NameField
        let unverifiedReason: Int
        /// GROUPS-DISTRO-DESIGN.md §6.7: a group message shown (an invitation, or a post in a
        /// joined group): its group, which the notification's thread and chatId are, and its
        /// LXMF hash, which the NSE records as counted so the app does not notify again.
        var group: ShownGroup? = nil
    }

    struct ShownGroup {
        let groupId: String
        let groupName: String
        let isInvite: Bool
        let hash: String
    }

    struct Result {
        /// Blobs pulled (and saved for the app).
        var pulled = 0
        /// The messages among them to show: not sent copies, transfers or
        /// delivery notifications.
        var shown: [Shown] = []
        /// This device has a distro but the pull did not complete: a message
        /// may be waiting, so the push must not be suppressed.
        var failed = false
        /// This device has no distro (or the app has not shared it yet).
        var noDistro = false
        /// The last round that completed still reported more in RFed: the pull
        /// stopped at its round cap, or the round after it failed (and `failed`
        /// says so). The message this push is for may be behind the ones
        /// pulled. Incomplete like `failed`, and the push must not be suppressed
        /// (DISTRO-SYNC-PROOF-DESIGN.md §7: a woken sync backlog ahead of real
        /// mail).
        var morePending = false
    }

    /// At most this many rounds, as the app's pull (RfedDistroClient).
    private static let roundsMax = 8

    /// Pull, save and unwrap. Blocking: call from the NSE's own thread.
    /// `deadline` bounds the link requests: each round must begin within what
    /// is left of it (never more than 10 s) and ends by it, even while a big
    /// page is still arriving. That page stays on RFed for the app's pull.
    /// `via`: the backup node's route when the wake named it (RFed-spec-next
    /// RFed.md §7.3): the pull goes there, after its active hello.
    static func run(identityHandle: UInt64, deadline: Date, via backup: PendingNotification.DistroPullRoute? = nil) -> Result {
        var result = Result()
        guard let key = PendingNotification.readSharedDistroKey(),
              let home = PendingNotification.readDistroPullRoute(),
              let dest = hexData((backup ?? home).destination), dest.count == 16 else {
            result.noDistro = true
            return result
        }
        let route = backup ?? home
        let distroHandle = key.withUnsafeBytes { raw -> UInt64 in
            retichat_identity_from_bytes(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(key.count))
        }
        guard distroHandle != 0 else {
            NSLog("[NSE-Distro] shared distro key did not load")
            result.failed = true
            return result
        }
        defer { _ = retichat_identity_destroy(distroHandle) }

        // A link request with no path leaves on no route and is never
        // answered (the iPad, 2026-09-26: 10 s, nothing reached RFed).
        guard ensurePath(to: dest, from: route.sources.compactMap(hexData), deadline: deadline) else {
            NSLog("[NSE-Distro] no path to rfed.link %@", String(route.destination.prefix(8)))
            result.failed = true
            return result
        }

        // GROUPS-DISTRO-DESIGN.md §6.7: what the app last said about its groups.
        let groups = PendingNotification.readNSEGroups()
        var invitesShown = Set<String>()

        // The rounds that completed: a round that fails ends the pull without
        // completing, so the line below counts only what ran.
        var completed = 0
        for round in 1...roundsMax {
            let left = deadline.timeIntervalSinceNow
            guard left > 1 else {
                NSLog("[NSE-Distro] no time left for round %d", round)
                result.failed = true
                break
            }
            // RFed-spec-next RFed.md §5.4: `/distro/pull` after the hello on
            // the same link, answered [true, [message, ...], more]; each
            // message starts with its Distro Address.
            let reply = RfedProtocol.helloThen(nodeLink: dest, device: identityHandle,
                                               requests: [["path": "/distro/pull"]], ceiling: left)
            guard reply["ok"] as? Bool == true, let answers = reply["answers"] as? [[String: Any]], answers.count == 2 else {
                // No answer: the path was there, so the link did not come up or a
                // request went unanswered. Until 2026-10-10 this said "RFed not reachable".
                NSLog("[NSE-Distro] pull round %d: no answer from RFed (%@)", round, reply["reason"] as? String ?? "?")
                result.failed = true
                break
            }
            // The active hello at the backup accepted: the app records it (§7.3).
            if round == 1, let backup, answers[0]["ok"] as? Bool == true {
                PendingNotification.writeBackupActivated(link: backup.destination)
            }
            guard answers[1]["ok"] as? Bool == true, let items = answers[1]["items"] as? [String] else {
                NSLog("[NSE-Distro] pull round %d: refused (%@)", round, answers[1]["reason"] as? String ?? answers[0]["reason"] as? String ?? "?")
                result.failed = true
                break
            }
            let blobs = items.compactMap { RfedProtocol.bytes(hex: $0) }
            let more = answers[1]["more"] as? Bool ?? false
            // Saved before anything else: the pull has drained RFed's queue.
            if !PendingNotification.saveNSEDistroBlobs(blobs) {
                result.failed = true
            }
            result.pulled += blobs.count
            for blob in blobs {
                guard let shown = unwrapToShow(blob, distroHandle: distroHandle, groups: groups) else { continue }
                // An invitation once per group id in a run (§6.7).
                if let g = shown.group, g.isInvite, !invitesShown.insert(g.groupId).inserted { continue }
                result.shown.append(shown)
            }
            NSLog("[NSE-Distro] pull round %d: %d blob(s), more=%d", round, blobs.count, more ? 1 : 0)
            completed = round
            result.morePending = more
            if !more { break }
        }
        // More pending ends the loop only two ways: every round ran and the cap
        // stopped it, or the round after the last completed one failed (said on
        // its own line above). The line says which, with the rounds that ran.
        if result.morePending && completed == roundsMax {
            NSLog("[NSE-Distro] more pending after %d rounds, the round cap (%d blobs): the rest waits for the next pull",
                  completed, result.pulled)
        } else if result.morePending {
            NSLog("[NSE-Distro] more pending when round %d failed, after %d completed round(s) (%d blobs): the rest waits for the next pull",
                  completed + 1, completed, result.pulled)
        }
        return result
    }

    // MARK: - Path

    /// A path to `dest` the network confirmed in this run, not one loaded from
    /// disk. RFed does not announce its service destinations, so the transport
    /// nodes on the way learn them only from a path request, and lose them when
    /// RFed restarts (its links to them are rebuilt). A stored path then leads
    /// to a node that drops the link request: the iPad, 2026-09-26 20:17 and
    /// 22:20, each a minute or two after an RFed restart (the 10 s link
    /// timeout, nothing reached RFed). So the NSE asks for the path, as the app
    /// does on every start (ConnectionStateManager.requestEssentialPaths), and
    /// waits up to 5 s for the answer, which teaches every node on the way.
    /// Unanswered: seed from an RFed node destination confirmed in this run
    /// (the propagation sync's), else use what is stored.
    /// Shared with NSEChannelPull; `label` names the destination in the log.
    static func ensurePath(to dest: Data, from sources: [Data], deadline: Date,
                           label: String = "rfed.link") -> Bool {
        requestPath(dest)
        let budget = min(5, max(deadline.timeIntervalSinceNow - 1, 0))
        if waitForVerifiedPath(dest, budget: budget) {
            NSLog("[NSE-Pull] path to %@ confirmed", label)
            return true
        }
        for source in sources where hasPath(source) && pathVerified(source) {
            if clonePath(from: source, to: dest), hasPath(dest) {
                NSLog("[NSE-Pull] %@: path request unanswered; seeded from %@", label, String(hexString(source).prefix(8)))
                return true
            }
        }
        if hasPath(dest) {
            NSLog("[NSE-Pull] %@: path request unanswered; using the stored path", label)
            return true
        }
        return false
    }

    private static func waitForVerifiedPath(_ hash: Data, budget: TimeInterval) -> Bool {
        hash.withUnsafeBytes {
            retichat_transport_wait_for_path_verified(
                $0.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(hash.count), budget) == 1
        }
    }

    private static func pathVerified(_ hash: Data) -> Bool {
        hash.withUnsafeBytes {
            retichat_transport_path_verified_this_session(
                $0.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(hash.count)) == 1
        }
    }

    private static func hasPath(_ hash: Data) -> Bool {
        hash.withUnsafeBytes {
            retichat_transport_has_path($0.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(hash.count)) == 1
        }
    }

    private static func requestPath(_ hash: Data) {
        _ = hash.withUnsafeBytes {
            retichat_transport_request_path($0.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(hash.count))
        }
    }

    private static func clonePath(from source: Data, to dest: Data) -> Bool {
        source.withUnsafeBytes { s in
            dest.withUnsafeBytes { d in
                retichat_transport_clone_path_and_identity(
                    s.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(source.count),
                    d.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(dest.count)) == 1
            }
        }
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Request

    /// One request on a fresh link identified as `identityHandle` (the RFed
    /// pulls take the caller from the link). Shared with NSEChannelPull.
    /// `timeoutSecs` bounds the link and how long the response may take to
    /// begin; a response still arriving is cut at `ceilingSecs`, the NSE's
    /// own budget (retichat_link_request_within).
    static func linkRequest(dest: Data, aspects: String, path: String, payload: Data,
                            identityHandle: UInt64, timeoutSecs: Double, ceilingSecs: Double) -> Data? {
        dest.withUnsafeBytes { destBuf in
            payload.withUnsafeBytes { payBuf in
                "rfed".withCString { app in
                    aspects.withCString { aspects in
                        path.withCString { path in
                            var outLen: UInt32 = 0
                            guard let ptr = retichat_link_request_within(
                                destBuf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(dest.count),
                                app, aspects, identityHandle, path,
                                payBuf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(payload.count),
                                timeoutSecs, ceilingSecs, &outLen) else { return nil }
                            let data = Data(bytes: ptr, count: Int(outLen))
                            lxmf_free_bytes(ptr, outLen)
                            return data
                        }
                    }
                }
            }
        }
    }

    // MARK: - Unwrap

    /// retichat_distro_unwrap's JSON (the app decodes the same keys). Its
    /// "fields" (the attachments) is not read here: the NSE shows the text,
    /// and the app stores the attachments when it imports the saved blob
    /// (RfedDistroClient.importNSEBlobs, DistroMessageStore). A photo with no
    /// caption shows with an empty body, as one sent to this device does.
    private struct Unwrapped: Decodable {
        let source_hash: String
        let timestamp: Double
        let title: String?
        let content: String?
        let is_delivery_notification: Bool
        let distro_transfer_key: String?
        let sent_by: String?
        let display_name_state: Int?
        let display_name: String?
        let signature_validated: Bool?
        let unverified_reason: Int?
        /// GROUPS-DISTRO-DESIGN.md §7, for §6.7: the LXMF hash, the group fields the unwrap
        /// reads, and whether it is a group sync (its object is not read here). `fields`, for a
        /// group message only: its GROUP_SENDER and GROUP_MEMBERS.
        let hash: String?
        let has_group_id: Bool?
        let group_id: String?
        let group_action: String?
        let group_name: String?
        let group_sync: Present?
        let fields: String?
    }

    /// Any JSON value: the key is there and not null.
    private struct Present: Decodable {
        init(from decoder: Decoder) throws {}
    }

    private static func unwrapToShow(_ blob: Data, distroHandle: UInt64, groups: NSEGroups?) -> Shown? {
        var outLen: UInt32 = 0
        let ptr = blob.withUnsafeBytes { raw in
            retichat_distro_unwrap(distroHandle, raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                   UInt32(blob.count), &outLen)
        }
        guard let ptr else { return nil }
        let json = Data(bytes: ptr, count: Int(outLen))
        rns_free_bytes(ptr, outLen)
        guard !json.isEmpty, let m = try? JSONDecoder().decode(Unwrapped.self, from: json) else { return nil }
        // GROUPS-DISTRO-DESIGN.md §6.7: group traffic is never shown as a DM. A group sync shows
        // nothing; a group message shows only as NSEGroupShow decides, titled and threaded as the
        // app's group notification.
        if m.group_sync != nil || m.has_group_id == true {
            let fields = LxmfFieldsDecoder.decode(m.fields.flatMap { Data(base64Encoded: $0) } ?? Data())
            let distro = blob.prefix(16).map { String(format: "%02x", $0) }.joined()
            let outcome = NSEGroupShow.decide(
                isGroupSync: m.group_sync != nil, groupId: m.group_id, action: m.group_action,
                groupName: m.group_name, members: fields.groupMembers ?? [], source: m.source_hash,
                groupSender: fields.groupSender, signatureValidated: m.signature_validated ?? false,
                unverifiedReason: m.unverified_reason, distro: distro, file: groups)
            let shownGroup: ShownGroup
            let content: String
            switch outcome {
            case .nothing:
                return nil
            case .invite(let groupId, let groupName):
                shownGroup = ShownGroup(groupId: groupId, groupName: groupName, isInvite: true, hash: m.hash ?? "")
                content = "Group invitation: \(groupName)"
            case .post(let groupId, let groupName):
                shownGroup = ShownGroup(groupId: groupId, groupName: groupName, isInvite: false, hash: m.hash ?? "")
                if fields.reaction == nil {
                    content = m.content ?? ""
                } else if let text = ReactionNotice.text(for: fields.reaction, chatId: groupId,
                                                         quotes: PendingNotification.readNSESentQuotes()) {
                    // REACTIONS-DESIGN.md §3 "Notifications": someone else's reaction to one of the
                    // user's posts, worded with it. The app applies every one when it pulls.
                    content = text
                } else {
                    NSLog("[NSE] distro pull: group reaction from %@ not shown", String(m.source_hash.prefix(8)))
                    return nil
                }
            }
            return Shown(senderHash: m.source_hash.lowercased(), title: "", content: content, timestamp: m.timestamp,
                         displayName: DisplayNames.distroNameField(state: m.display_name_state, name: m.display_name),
                         unverifiedReason: DisplayNames.distroReason(validated: m.signature_validated,
                                                                     unverifiedReason: m.unverified_reason),
                         group: shownGroup)
        }
        // Sent copies are the user's own messages (SPEC §17.11), a transfer
        // is an offer the app acts on, a delivery notification has no text.
        if m.sent_by != nil || !(m.distro_transfer_key ?? "").isEmpty || m.is_delivery_notification {
            return nil
        }
        let fields = LxmfFieldsDecoder.decode(m.fields.flatMap { Data(base64Encoded: $0) } ?? Data())
        // Any other Distro control message (a channel join or leave, a kind a later build adds) is
        // no message, as the app's unwrap drops it (RfedDistroClient): never shown.
        if let type = fields.distroControlType {
            NSLog("[NSE] distro pull: Distro control message %@ from %@ not shown", type, String(m.source_hash.prefix(8)))
            return nil
        }
        // REACTIONS-DESIGN.md §3 "Notifications": a reaction is shown only as someone else's to one
        // of the user's own messages in the chat with its source, worded with it. The app applies
        // every one when it pulls.
        var content = m.content ?? ""
        let reaction = fields.reaction
        if reaction != nil {
            guard let text = ReactionNotice.text(for: reaction, chatId: m.source_hash,
                                                 quotes: PendingNotification.readNSESentQuotes()) else {
                NSLog("[NSE] distro pull: reaction from %@ not shown", String(m.source_hash.prefix(8)))
                return nil
            }
            content = text
        }
        return Shown(senderHash: m.source_hash.lowercased(), title: m.title ?? "",
                     content: content, timestamp: m.timestamp,
                     displayName: DisplayNames.distroNameField(state: m.display_name_state, name: m.display_name),
                     unverifiedReason: DisplayNames.distroReason(validated: m.signature_validated,
                                                                 unverifiedReason: m.unverified_reason))
    }

    static func hexData(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

// BEGIN NSEDistroPullDecoder
// Foundation only: tests/NSEDistroPullTests.swift compiles this block on its own.

/// The `/distro/pull` and `/channel/pull` response: msgpack [ [[bin distro_hash, bin blob], …], bool more ].
enum NSEDistroPullDecoder {

    /// The blobs and the more-pending flag; nil for an error code (a bare
    /// integer) or anything malformed.
    static func decode(_ data: Data) -> ([Data], Bool)? {
        var r = Reader(bytes: [UInt8](data))
        guard r.arrayCount() == 2, let pairs = r.arrayCount() else { return nil }
        var blobs: [Data] = []
        for _ in 0..<pairs {
            guard r.arrayCount() == 2, r.bin() != nil, let blob = r.bin() else { return nil }
            blobs.append(blob)
        }
        guard let more = r.bool() else { return nil }
        return (blobs, more)
    }

    private struct Reader {
        let bytes: [UInt8]
        var i = 0

        mutating func byte() -> UInt8? {
            guard i < bytes.count else { return nil }
            defer { i += 1 }
            return bytes[i]
        }

        mutating func uint(_ n: Int) -> Int? {
            guard i + n <= bytes.count else { return nil }
            var v = 0
            for _ in 0..<n { v = (v << 8) | Int(bytes[i]); i += 1 }
            return v
        }

        mutating func arrayCount() -> Int? {
            guard let t = byte() else { return nil }
            switch t {
            case 0x90...0x9F: return Int(t & 0x0F)
            case 0xDC: return uint(2)
            case 0xDD: return uint(4)
            default: return nil
            }
        }

        mutating func bin() -> Data? {
            guard let t = byte() else { return nil }
            let n: Int?
            switch t {
            case 0xC4: n = uint(1)
            case 0xC5: n = uint(2)
            case 0xC6: n = uint(4)
            default: n = nil
            }
            guard let n, i + n <= bytes.count else { return nil }
            defer { i += n }
            return Data(bytes[i..<i + n])
        }

        mutating func bool() -> Bool? {
            switch byte() {
            case 0xC2: return false
            case 0xC3: return true
            default: return nil
            }
        }
    }
}
// END NSEDistroPullDecoder
