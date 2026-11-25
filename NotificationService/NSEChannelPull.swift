import Foundation

// MARK: - Channel pull for a push (2026-09-26)
//
// A channel with "Push All Messages" on is woken like LXMF, and the wake names
// the channel (RFed-spec-next RFed.md §6.3; opened with the alias in
// NotificationService). The post waits in RFed's queue for this device; only
// /channel/pull on the channel node's rfed.link, after the hello, over a link
// identified as this device, hands it over (§3.5, §4.4; until 2026-10-18:
// /rfed/pull on rfed.channel.pull). Until 2026-09-26 the NSE ran only a propagation
// sync and a distro pull, found nothing, and hid the notification (and RFed
// woke channel subscribers under a key no push token was registered under, so
// the push never came at all: RFed-rust 7225295).
//
// The app shares, per channel with push on, the name (the channel message key
// derives from it), the pull destination and its path seeds
// (PendingNotification.ChannelPushEntry). Every pulled blob is saved for the
// app first (the pull drained RFed's queue); the app ingests them as a pull of
// its own (RfedChannelClient.importNSEBlobs). The NSE shows a message only
// when its signature verifies, as the app accepts only those.
//
// A post signed by the user's own distro is the user's own, as one signed by
// this device is (RFed-spec Channel.md "Own posts", 2026-10-03): a device that
// holds a distro posts as it, and RFed fans every post out to the subscribers,
// the sender's other devices included. It is saved for the app (which stores it
// as outgoing) and never shown. The distro's hash is derived from the key the
// app shared in the App Group Keychain (PendingNotification.readSharedDistroKey),
// the one the distro pull uses; with no key shared the device holds no distro.

enum NSEChannelPull {

    struct Shown {
        let senderHash: String
        let content: String
        let timestamp: Double
        /// The post time in milliseconds, as the app records channelNameAtMs.
        let timestampMs: Double
        /// The post's own Channel Display Name (DISPLAY_NAMES.md §2.3).
        let displayName: DisplayNames.NameField
    }

    struct Result {
        var pulled = 0
        var shown: [Shown] = []
        /// The channel is known and its pull did not complete: a message may
        /// be waiting, so the push must not be hidden.
        var failed = false
        /// No directory entry for the channel (push off, or an app that has
        /// not written the directory yet).
        var unknownChannel = false
        /// The channel's "Notifications" toggle.
        var notify = true
        /// A known channel whose Notifications are off: nothing about it is
        /// shown, not even the generic alert when a pull fails.
        var silenced: Bool { !unknownChannel && !notify }
        var channelName = ""
        var channelHex = ""
    }

    /// At most this many rounds, as the distro pull.
    private static let roundsMax = 8

    /// Pull, save and unpack. Blocking: call from the NSE's own thread.
    /// `ownHash` is this device's lxmf.delivery hash: RFed fans a publish
    /// back to its sender, and the app never notifies its own echo.
    /// `via`: the backup node's route when the wake named it (RFed-spec-next
    /// RFed.md §7.3): the backup holds the channels at home, and the pull goes
    /// there, after its active hello.
    static func run(channelHex: String, identityHandle: UInt64, ownHash: Data, deadline: Date,
                    via backup: PendingNotification.DistroPullRoute? = nil) -> Result {
        var result = Result()
        let key = channelHex.lowercased()
        guard let entry = PendingNotification.readChannelPushDirectory()[key],
              let channel = NSEDistroPull.hexData(entry.channel), channel.count == 16,
              let dest = NSEDistroPull.hexData(backup?.destination ?? entry.pull), dest.count == 16 else {
            result.unknownChannel = true
            return result
        }
        result.notify = entry.notify
        result.channelName = entry.name
        result.channelHex = key
        let sources = backup?.sources ?? entry.sources

        guard NSEDistroPull.ensurePath(to: dest, from: sources.compactMap(NSEDistroPull.hexData),
                                       deadline: deadline, label: "rfed.link") else {
            NSLog("[NSE-Channel] no path to rfed.link %@", String((backup?.destination ?? entry.pull).prefix(8)))
            result.failed = true
            return result
        }

        // RFed-spec-next RFed.md §4.4: `/channel/pull` with the channel, after
        // the hello on the same link (§3.1), which the link's identity, this
        // device, says.
        let pull: [String: Any] = ["path": "/channel/pull", "channel": key]
        // The hash of the distro this device holds, if it holds one (its posts are its own).
        let distroHex = sharedDistroHash().map { $0.map { String(format: "%02x", $0) }.joined() }
        for round in 1...roundsMax {
            let left = deadline.timeIntervalSinceNow
            guard left > 1 else {
                NSLog("[NSE-Channel] no time left for round %d", round)
                result.failed = true
                break
            }
            let reply = RfedProtocol.helloThen(nodeLink: dest, device: identityHandle, requests: [pull], ceiling: left)
            guard reply["ok"] as? Bool == true, let answers = reply["answers"] as? [[String: Any]], answers.count == 2 else {
                NSLog("[NSE-Channel] pull round %d: RFed not reachable (%@)", round, reply["reason"] as? String ?? "?")
                result.failed = true
                break
            }
            // The active hello at the backup accepted: the app records it (§7.3).
            if round == 1, let backup, answers[0]["ok"] as? Bool == true {
                PendingNotification.writeBackupActivated(link: backup.destination)
            }
            // [true, [post, ...], more]: each post the wire payload after its channel.
            guard answers[1]["ok"] as? Bool == true, let items = answers[1]["items"] as? [String] else {
                NSLog("[NSE-Channel] pull round %d: refused (%@)", round, answers[1]["reason"] as? String ?? answers[0]["reason"] as? String ?? "?")
                result.failed = true
                break
            }
            let blobs = items.compactMap { RfedProtocol.bytes(hex: $0) }
            let more = answers[1]["more"] as? Bool ?? false
            // Saved before anything else: the pull has drained RFed's queue.
            if !PendingNotification.saveNSEChannelBlobs(blobs.map { (channel: channel, blob: $0) }) {
                result.failed = true
            }
            result.pulled += blobs.count
            if entry.notify {
                let ownHex = ownHash.map { String(format: "%02x", $0) }.joined()
                for blob in blobs {
                    if let shown = unpackToShow(name: entry.name, lxmfData: channel + blob),
                       !NSEChannelOwnPost.isOwn(sourceHex: shown.senderHash, deviceHex: ownHex, distroHex: distroHex) {
                        result.shown.append(shown)
                    }
                }
            }
            NSLog("[NSE-Channel] pull round %d: %d blob(s), more=%d", round, blobs.count, more ? 1 : 0)
            if !more { break }
        }
        return result
    }

    /// The `lxmf.delivery` hash of the distro this device holds, from the key the app
    /// shared in the App Group Keychain; nil when it holds none (or the key does not
    /// load). Not the identity hash: the distro's address is the hash its posts name
    /// as their source.
    static func sharedDistroHash() -> Data? {
        guard let key = PendingNotification.readSharedDistroKey() else { return nil }
        let handle = key.withUnsafeBytes { raw -> UInt64 in
            retichat_identity_from_bytes(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(key.count))
        }
        guard handle != 0 else {
            NSLog("[NSE-Channel] shared distro key did not load")
            return nil
        }
        defer { _ = retichat_identity_destroy(handle) }
        var hash = [UInt8](repeating: 0, count: 16)
        guard retichat_distro_delivery_hash(handle, &hash, 16) == 16 else { return nil }
        return Data(hash)
    }

    private static func unpackToShow(name: String, lxmfData: Data) -> Shown? {
        var outLen: UInt32 = 0
        guard let ptr = name.withCString({ cName in
            lxmfData.withUnsafeBytes { buf in
                retichat_channel_lxm_unpack(cName, buf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                            UInt32(lxmfData.count), &outLen)
            }
        }) else { return nil }
        let raw = Data(bytes: ptr, count: Int(outLen))
        lxmf_free_bytes(ptr, outLen)
        guard let message = NSEChannelUnpackDecoder.decode(raw), message.signatureValidated else { return nil }
        return Shown(senderHash: message.sourceHash.map { String(format: "%02x", $0) }.joined(),
                     content: message.content,
                     timestamp: Double(message.timestampMs) / 1000,
                     timestampMs: Double(message.timestampMs),
                     displayName: message.displayName)
    }
}

// BEGIN NSEChannelUnpackDecoder
// Foundation only: tests/NSEChannelPullTests.swift compiles this block on its
// own, with Retichat/Bridge/LxmfFields.swift (ChannelUnpackLayout, DisplayNames).

/// RFed-spec Channel.md "Own posts": a post is the user's own when its source is
/// this device's `lxmf.delivery` hash or the hash of the distro this device holds
/// (`distroHex`, nil when none), whichever of the user's devices sent it. The
/// NSE never shows one. The same rule as the app's DistroCodec.isOwnChannelPost
/// (the NSE target does not compile DistroCodec.swift; the test pins the two
/// together). An empty hash matches nothing.
enum NSEChannelOwnPost {
    static func isOwn(sourceHex: String, deviceHex: String, distroHex: String?) -> Bool {
        guard !sourceHex.isEmpty else { return false }
        if sourceHex.lowercased() == deviceHex.lowercased() { return true }
        if let distroHex { return sourceHex.lowercased() == distroHex.lowercased() }
        return false
    }
}

/// The output of retichat_channel_lxm_unpack, as the NSE shows it. The layout
/// is read by ChannelUnpackLayout, the parser RetichatBridge.channelLxmUnpack
/// uses too, trailer (the post's Channel Display Name) included.
enum NSEChannelUnpackDecoder {
    struct Message: Equatable {
        let sourceHash: Data
        let timestampMs: UInt64
        let signatureValidated: Bool
        let title: String
        let content: String
        /// The post's own 0xD1 (.absent unless the signature validated).
        let displayName: DisplayNames.NameField
    }

    static func decode(_ raw: Data) -> Message? {
        guard let m = ChannelUnpackLayout.decode(raw) else { return nil }
        return Message(
            sourceHash: m.sourceHash,
            timestampMs: m.timestampMs,
            signatureValidated: m.signatureValidated,
            title: String(decoding: m.title, as: UTF8.self),
            content: String(decoding: m.content, as: UTF8.self),
            displayName: m.displayName)
    }
}
// END NSEChannelUnpackDecoder
