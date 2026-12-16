//
//  RfedProtocol.swift
//  Retichat
//
//  RFed's standard, version 3 (RFed-spec-next RFed.md), as the app calls it:
//  thin Swift over the `retichat_rfed_*` calls of rust/retichat-ffi, which wrap
//  app-links' `rfed_app` facade, the one the Android app calls too. The forms
//  of every request, answer, push and wake are made and read there, in Rust,
//  once for both phones; this file only moves bytes and JSON across.
//
//  Self-contained (no app types), so the notification extension can take it.
//  Callbacks from Rust run on a thread of the stack's: hop to the main actor
//  before touching the UI.
//
//  See DESIGN_PRINCIPLES.md — must be considered on every reply.
//

import Foundation

enum RfedProtocol {

    // MARK: - Plain values

    /// Lowercase hex.
    nonisolated static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Bytes from hex; nil when it is not hex.
    nonisolated static func bytes(hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(bytes: chars[i..<i + 2], encoding: .ascii) ?? "", radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }

    nonisolated private static func json(_ ptr: UnsafeMutablePointer<CChar>?) -> [String: Any]? {
        guard let ptr else { return nil }
        defer { rns_free_string(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    nonisolated private static func text(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { rns_free_string(ptr) }
        return String(cString: ptr)
    }

    nonisolated private static func taking(_ ptr: UnsafeMutablePointer<UInt8>?, _ len: UInt32) -> Data? {
        guard let ptr else { return len == 0 ? Data() : nil }
        defer { rns_free_bytes(ptr, len) }
        return Data(bytes: ptr, count: Int(len))
    }

    nonisolated private static func encoded(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - §2 The node

    /// What is known of an RFed node, from the newest announces held.
    nonisolated struct Node: Sendable {
        let link: Data
        let propagation: Data
        let heard: Bool
        /// Version 3: a node of the standard, the only kind a moved app uses.
        let usable: Bool
        let version: Int?
        /// The cost of a post in the default tier; nil when none is asked.
        let cost: Int?
        let backup: Bool
        /// What LXMF takes a stamp at there (its cost less its flexibility).
        let lxmfAsks: Int?
        let name: String?
    }

    nonisolated static func node(identityHex: String) -> Node? {
        guard let id = bytes(hex: identityHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()), id.count == 16 else { return nil }
        let object = id.withUnsafeBytes { buf in
            json(retichat_rfed_node(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(id.count)))
        }
        guard let object, let link = (object["link"] as? String).flatMap({ bytes(hex: $0) }),
              let propagation = (object["propagation"] as? String).flatMap({ bytes(hex: $0) }) else { return nil }
        return Node(link: link, propagation: propagation,
                    heard: object["heard"] as? Bool ?? false,
                    usable: object["usable"] as? Bool ?? false,
                    version: object["version"] as? Int,
                    cost: object["cost"] as? Int,
                    backup: object["backup"] as? Bool ?? false,
                    lxmfAsks: object["lxmf_asks"] as? Int,
                    name: object["name"] as? String)
    }

    // MARK: - §3.3 Requests and answers

    /// The data of a request: `object` names its `path` and its fields
    /// (app-links `rfed_app::request`); nil when the object is not one.
    nonisolated static func request(_ object: [String: Any]) -> Data? {
        guard let text = encoded(object) else { return nil }
        var len: UInt32 = 0
        let ptr = text.withCString { retichat_rfed_request($0, &len) }
        return taking(ptr, len)
    }

    /// The node's answer to the request on `path`, read: `ok`, and `reason`
    /// or what the answer carries. No answer reads as not ok, "no answer".
    nonisolated static func read(_ path: String, _ answer: Data?) -> [String: Any] {
        guard let answer, !answer.isEmpty else { return ["ok": false, "reason": "no answer"] }
        let object = path.withCString { p in
            answer.withUnsafeBytes { buf in
                json(retichat_rfed_read(p, buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(answer.count)))
            }
        }
        return object ?? ["ok": false, "reason": "unreadable"]
    }

    /// Whether the answer to the request on `path` accepted it, and the
    /// node's reason when not.
    nonisolated static func accepted(_ path: String, _ answer: Data?) -> (ok: Bool, reason: String?) {
        let object = read(path, answer)
        let ok = object["ok"] as? Bool ?? false
        return (ok, ok ? nil : object["reason"] as? String)
    }

    /// A pull page: its items and whether more is left; nil when refused.
    nonisolated static func page(_ path: String, _ answer: Data?) -> (items: [Data], more: Bool)? {
        let object = read(path, answer)
        guard object["ok"] as? Bool == true else { return nil }
        let items = (object["items"] as? [String] ?? []).compactMap { bytes(hex: $0) }
        return (items, object["more"] as? Bool ?? false)
    }

    /// A push from the node, read; nil when not the standard's form.
    nonisolated static func readPush(_ path: String, _ data: Data) -> [String: Any]? {
        path.withCString { p in
            data.withUnsafeBytes { buf in
                json(retichat_rfed_read_push(p, buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(data.count)))
            }
        }
    }

    /// What to send after a hello (`rfed_app::after_hello`).
    nonisolated static func afterHello(own: [String: Any], hello: [String: Any]) -> [String: Any]? {
        guard let own = encoded(own), let hello = encoded(hello) else { return nil }
        return own.withCString { o in hello.withCString { h in json(retichat_rfed_after_hello(o, h)) } }
    }

    // MARK: - §3.1 The held link's hello

    /// A closure kept for a callback from Rust that may come more than once.
    nonisolated final class Callback: @unchecked Sendable {
        let call: @Sendable (String) -> Void
        init(_ call: @escaping @Sendable (String) -> Void) { self.call = call }
    }

    /// The callbacks kept alive while Rust may call them, by what they are for.
    nonisolated(unsafe) private static var kept: [String: Callback] = [:]
    nonisolated private static let keptLock = NSLock()

    nonisolated private static func keep(_ key: String, _ call: @escaping @Sendable (String) -> Void) -> UnsafeMutableRawPointer {
        let callback = Callback(call)
        keptLock.lock(); kept[key] = callback; keptLock.unlock()
        return Unmanaged.passUnretained(callback).toOpaque()
    }

    /// The callback kept under `key`, or `call` kept there now. For a hello
    /// set again while one is on its way (the backup's silent and active
    /// hellos, RfedBackup): the hello on its way still holds the first one's
    /// pointer, so that one is never released.
    nonisolated private static func keepOnce(_ key: String, _ call: @escaping @Sendable (String) -> Void) -> UnsafeMutableRawPointer {
        keptLock.lock(); defer { keptLock.unlock() }
        if let held = kept[key] { return Unmanaged.passUnretained(held).toOpaque() }
        let callback = Callback(call)
        kept[key] = callback
        return Unmanaged.passUnretained(callback).toOpaque()
    }

    nonisolated private static let jsonTrampoline: retichat_rfed_json_cb = { context, json in
        guard let context, let json else { return }
        Unmanaged<Callback>.fromOpaque(context).takeUnretainedValue().call(String(cString: json))
    }

    /// Say `/hello` on each new held link to `nodeLink`, after identify; the
    /// link is ACTIVE only once the node accepts it. `answered` gets each
    /// outcome as JSON. Set before the link opens; set again, it replaces the
    /// hello (active or silent, `since`, §3.2). The first `answered` for each
    /// of the two is kept, one for active hellos and one for silent ones: a
    /// hello on its way may still call it, and its answer tells which hello
    /// it answers (RfedBackup).
    nonisolated static func setHello(nodeLink: Data, active: Bool, since: Int64?, _ answered: @escaping @Sendable (String) -> Void) {
        let context = keepOnce("hello:" + hex(nodeLink) + (active ? ":active" : ":silent"), answered)
        nodeLink.withUnsafeBytes { buf in
            _ = retichat_rfed_set_hello(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(nodeLink.count),
                                        active ? 1 : 0, since ?? -1, jsonTrampoline, context)
        }
    }

    /// No hello on new links to `nodeLink` from now on: a link that says
    /// `/forget` in place of its hello (§3.6), after a refused one (§7.3).
    nonisolated static func clearHello(nodeLink: Data) {
        nodeLink.withUnsafeBytes { buf in
            _ = retichat_rfed_clear_hello(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(nodeLink.count))
        }
    }

    /// The hello, then `requests` (objects as `request` takes them), in turn
    /// on one link to `nodeLink` identified as `device`: what the
    /// notification extension does, holding no link. Blocks until the
    /// answers come or `ceiling` seconds pass. `{"ok": true, "answers": [...]}`,
    /// the hello's first, each as `read` gives it; or `{"ok": false, "reason"}`.
    nonisolated static func helloThen(nodeLink: Data, device: UInt64, requests: [[String: Any]], ceiling: Double) -> [String: Any] {
        guard let list = try? JSONSerialization.data(withJSONObject: requests),
              let text = String(data: list, encoding: .utf8) else { return ["ok": false, "reason": "requests"] }
        let ptr = nodeLink.withUnsafeBytes { buf in
            text.withCString { retichat_rfed_hello_then(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(nodeLink.count),
                                                       device, $0, ceiling) }
        }
        return json(ptr) ?? ["ok": false, "reason": "no answer read"]
    }

    /// The hello again on the active link held to `nodeLink` (§10).
    @discardableResult
    nonisolated static func helloAgain(nodeLink: Data) -> Bool {
        nodeLink.withUnsafeBytes { buf in
            retichat_rfed_hello_again(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(nodeLink.count)) == 1
        }
    }

    /// `heard(node identity hex)` on each `lxmf.propagation` announce heard
    /// with LXMF's terms (§8), on a thread of the stack's. One for the process.
    nonisolated static func onPropagationHeard(_ heard: @escaping @Sendable (String) -> Void) {
        _ = retichat_rfed_on_propagation_heard(jsonTrampoline, keep("propagation heard", heard))
    }

    /// `heard(json)` on each node's `rfed.link` announce, a path response
    /// included: `{"node", "link", "name", "version", "backup", "usable",
    /// "hops"}`, `hops` null when no path is held: home's, and the path
    /// response of the node home named as the backup (`backupNamed`). On a
    /// thread of the stack's. One for the process.
    nonisolated static func onNodeHeard(_ heard: @escaping @Sendable (String) -> Void) {
        _ = retichat_rfed_on_node_heard(jsonTrampoline, keep("node heard", heard))
    }

    /// The node at `linkHex` that home named as the backup (`/backup`), as
    /// `onNodeHeard` gives a node, when Reticulum holds its announce; else
    /// nil, once its path is asked for: the path response then comes to
    /// `onNodeHeard` (app-links rfed_app::backup_named).
    nonisolated static func backupNamed(linkHex: String) -> [String: Any]? {
        guard let link = bytes(hex: linkHex.lowercased()), link.count == 16 else { return nil }
        return link.withUnsafeBytes { buf in
            json(retichat_rfed_backup_named(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(link.count)))
        }
    }

    // MARK: - §4.2 Stamps

    /// A post's stamp at `cost`: nil for no stamp (cost 0); nil, nil when none was made.
    nonisolated static func postStamp(channel: Data, post: Data, cost: UInt32) -> Data?? {
        var len: UInt32 = 0
        let ptr = channel.withUnsafeBytes { c in
            post.withUnsafeBytes { p in
                retichat_rfed_post_stamp(c.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                         p.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(post.count), cost, &len)
            }
        }
        if ptr == nil { return cost == 0 ? .some(nil) : nil }
        return .some(taking(ptr, len))
    }

    // MARK: - §5 Distros

    nonisolated static func distroRegister(distro: UInt64, devicePublicKey: Data) -> Data? {
        var len: UInt32 = 0
        let ptr = devicePublicKey.withUnsafeBytes { buf in
            retichat_rfed_distro_register(distro, buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(devicePublicKey.count), &len)
        }
        return taking(ptr, len)
    }

    /// The Distro announce's app_data, as clients read it (§5.2): the
    /// Announce Display Name, cleaned, and the Distro flag.
    nonisolated static func distroAppData(announceName: String) -> Data? {
        var len: UInt32 = 0
        let name = Data(announceName.utf8)
        let ptr = name.withUnsafeBytes { buf in
            retichat_rfed_distro_app_data(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(name.count), &len)
        }
        return taking(ptr, len)
    }

    /// Whether `distroAnnounce` would wait for the Distro Address's network
    /// stamp. It is being made from then on.
    nonisolated static func distroAnnounceWaits(distro: UInt64) -> Bool {
        retichat_rfed_distro_announce_waits(distro) == 1
    }

    nonisolated static func distroAnnounce(distro: UInt64, appData: Data?, ratchet: Data?) -> Data? {
        var len: UInt32 = 0
        let app = appData ?? Data()
        let r = ratchet ?? Data()
        let ptr = app.withUnsafeBytes { a in
            r.withUnsafeBytes { rb in
                retichat_rfed_distro_announce(distro,
                                              appData == nil ? nil : a.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(app.count),
                                              ratchet == nil ? nil : rb.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(r.count),
                                              &len)
            }
        }
        return taking(ptr, len)
    }

    /// The data of `/distro/sync`: the LXMF message for the Distro, marked and
    /// stamped at `cost`. Off the main thread: the stamp takes time.
    nonisolated static func distroSync(message: Data, cost: UInt32) -> Data? {
        var len: UInt32 = 0
        let ptr = message.withUnsafeBytes { buf in
            retichat_rfed_distro_sync(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(message.count), cost, &len)
        }
        return taking(ptr, len)
    }

    // MARK: - §6 The alias and its wakes

    /// A new identity's private key (64 bytes), for the alias.
    nonisolated static func newIdentityKey() -> Data? {
        var key = Data(count: 64)
        let written = key.withUnsafeMutableBytes { retichat_rfed_new_identity($0.baseAddress?.assumingMemoryBound(to: UInt8.self)) }
        return written == 64 ? key : nil
    }

    nonisolated static func wakeAddress(alias: UInt64) -> Data? {
        text(retichat_rfed_wake_address(alias)).flatMap { bytes(hex: $0) }
    }

    /// A wake as a bridge's push carries it (`rfed.wake`, base64 decoded),
    /// opened with the alias: ok, node, message, channel, names_home.
    nonisolated static func openWake(alias: UInt64, encrypted: Data, home: [Data]) -> [String: Any]? {
        let homeBytes = home.reduce(Data(), +)
        return encrypted.withUnsafeBytes { e in
            homeBytes.withUnsafeBytes { h in
                json(retichat_rfed_open_wake(alias, e.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(encrypted.count),
                                             h.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(homeBytes.count)))
            }
        }
    }

    /// Host the alias's wake address, proving every packet that reaches it.
    @discardableResult
    nonisolated static func hostWake(alias: UInt64, home: [Data], _ onWake: @escaping @Sendable (String) -> Void) -> Bool {
        let context = keep("wake:\(alias)", onWake)
        let homeBytes = home.reduce(Data(), +)
        return homeBytes.withUnsafeBytes { h in
            retichat_rfed_host_wake(alias, h.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(homeBytes.count),
                                    jsonTrampoline, context) == 0
        }
    }

    /// Announce the hosted wake address on `interfaces` (nil: every one up).
    @discardableResult
    nonisolated static func announceWake(alias: UInt64, interfaces: [String]?) -> Int {
        guard let interfaces else { return Int(retichat_rfed_announce_wake(alias, nil)) }
        return Int(interfaces.joined(separator: "\n").withCString { retichat_rfed_announce_wake(alias, $0) })
    }

    /// A one-shot callback, released once it is called.
    nonisolated final class Once: @unchecked Sendable {
        let call: @Sendable (String) -> Void
        init(_ call: @escaping @Sendable (String) -> Void) { self.call = call }
    }

    nonisolated private static let onceJson: retichat_rfed_json_cb = { context, json in
        guard let context else { return }
        Unmanaged<Once>.fromOpaque(context).takeRetainedValue().call(json.map { String(cString: $0) } ?? "")
    }

    nonisolated private static let onceFlag: retichat_rfed_flag_cb = { context, value in
        guard let context else { return }
        Unmanaged<Once>.fromOpaque(context).takeRetainedValue().call(value != 0 ? "1" : "0")
    }

    /// `/register` (`token`) or `/unregister` (nil) at the bridge's `rfed.push`,
    /// on a link identified with the alias; `done` gets `{"ok": ...}`. False
    /// when it could not go (the bridge's key is not known yet).
    @discardableResult
    nonisolated static func bridgeToken(bridge: Data, alias: UInt64, token: String?, environment: String?,
                                        _ done: @escaping @Sendable (String) -> Void) -> Bool {
        let once = Unmanaged.passRetained(Once(done))
        let went = bridge.withUnsafeBytes { b -> Int32 in
            let call = { (t: UnsafePointer<CChar>?, e: UnsafePointer<CChar>?) -> Int32 in
                retichat_rfed_bridge_token(b.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(bridge.count), alias,
                                           t, e, onceJson, once.toOpaque())
            }
            switch (token, environment) {
            case let (t?, e?): return t.withCString { tp in e.withCString { ep in call(tp, ep) } }
            case let (t?, nil): return t.withCString { tp in call(tp, nil) }
            default: return call(nil, nil)
            }
        }
        if went != 0 { once.release() }
        return went == 0
    }

    /// Today's removal of the push token filed under the Device Address,
    /// with a proof asked for (§11); `proved` is told whether the bridge proved it.
    @discardableResult
    nonisolated static func oldTokenRemoval(bridge: Data, apple: Bool, device: Data, _ proved: @escaping @Sendable (Bool) -> Void) -> Bool {
        let once = Unmanaged.passRetained(Once { proved($0 == "1") })
        let went = bridge.withUnsafeBytes { b in
            device.withUnsafeBytes { d in
                retichat_rfed_old_token_removal(b.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(bridge.count), apple ? 1 : 0,
                                                d.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(device.count),
                                                onceFlag, once.toOpaque())
            }
        }
        if went != 0 { once.release() }
        return went == 0
    }
}
