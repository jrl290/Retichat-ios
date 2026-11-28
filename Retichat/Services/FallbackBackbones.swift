//
//  FallbackBackbones.swift
//  Retichat
//
//  Which public fallback backbones generateConfig writes into the stack
//  config. Foundation only and free of the network, so
//  tests/FallbackBackbonesTests.swift runs both branches as they are.
//

import Foundation

enum FallbackBackbones {
    /// The fallback backbones for a generated config.
    ///
    /// Only when the user left "Default TCP" on AND configured no interface
    /// of their own, as the setting documents and Android's StackRuntime
    /// does (`useDefault = interfaces.isEmpty() && isDefaultTcpEnabled`).
    /// Otherwise none: a first launch with the setting off once dialled
    /// three public backbones before the user could add an interface.
    ///
    /// - probed: the endpoints startService's probe found reachable (empty
    ///   when it skipped the probe or found none).
    /// - pool: the unprobed pool to pick from when `probed` is empty; called
    ///   only when fallbacks are wanted.
    static func select(defaultTcpEnabled: Bool,
                       hasConfiguredInterfaces: Bool,
                       probed: [(host: String, port: Int)],
                       pool: () -> [(host: String, port: Int)]) -> [(host: String, port: Int)] {
        guard defaultTcpEnabled, !hasConfiguredInterfaces else { return [] }
        return probed.isEmpty ? pool() : probed
    }

    // MARK: - Picking them (James, 2026-10-21)
    //
    // "Make Android and iOS probe all default backbones at once and take the
    // first three that answer", and "Add a blacklist also". Tested one at a
    // time, each backbone that was down cost its whole 5 s before the stack
    // could start: with two of the seven down, 5.5 s on average, up to 10.5 s.
    // Android: DefaultEndpointManager.pick.

    typealias Endpoint = (host: String, port: Int)

    /// How long a backbone that failed its start-up test is skipped.
    static let skipSeconds: TimeInterval = 24 * 60 * 60

    static func key(_ endpoint: Endpoint) -> String { "\(endpoint.host):\(endpoint.port)" }

    static func isSkipped(_ failedAt: [String: Double], _ endpoint: Endpoint, now: Double) -> Bool {
        guard let at = failedAt[key(endpoint)] else { return false }
        return now - at >= 0 && now - at < skipSeconds
    }

    /// What `pick` waits on: a test's answer, or the gateway's list.
    private enum PickEvent: Sendable {
        case tested(index: Int, ok: Bool)
        case listed([Endpoint])
    }

    /// Tests `order`'s backbones at once and returns the first `count` to
    /// answer, in the order they answered. Those `failedAt` marks within
    /// `skipSeconds` are tested only once the rest can't make up `count`.
    /// Fewer answering are padded in `order`, skipped ones last, so the stack
    /// has backbones to reconnect to once the network is back. Tests still
    /// running carry on after the return; when all are done, `record` gets
    /// the updated skip list (`updatedSkipList`).
    ///
    /// `listed`, the gateway's servers (James, 2026-11-28: "The gateway's
    /// list"), is asked at the same time and given `timeout`. Its servers are
    /// tested when it answers, skipped or not, in what is left of `timeout`;
    /// those that answer come first, and the pick waits for them as long as
    /// they may. Their tests are not in the skip list, unless the seven's own
    /// test was already running. Android: DefaultEndpointManager.pick.
    static func pick(order: [Endpoint],
                     failedAt: [String: Double],
                     now: Double,
                     timeout: TimeInterval,
                     count: Int = 3,
                     probe: @escaping (Endpoint) async -> Bool,
                     record: @escaping ([String: Double]) -> Void,
                     listed: (() async -> [Endpoint])? = nil) async -> [Endpoint] {
        let started = Date()
        let left = { max(0, timeout - Date().timeIntervalSince(started)) }
        let skipped = order.filter { isSkipped(failedAt, $0, now: now) }
        let fresh = order.filter { !isSkipped(failedAt, $0, now: now) }
        let (events, sink) = AsyncStream<PickEvent>.makeStream()
        var tested: [Endpoint] = []
        // The seven's tests at the full timeout, which the skip list is made of.
        var counted: [(Endpoint, Task<Bool, Never>)] = []
        var inFlight = Set<String>()
        var results: [(Endpoint, Bool)] = []
        func done(_ endpoint: Endpoint) -> Bool { results.contains { key($0.0) == key(endpoint) } }
        func test(_ endpoints: [Endpoint], within: TimeInterval, counts: Bool) {
            for endpoint in endpoints where !inFlight.contains(key(endpoint)) && !done(endpoint) {
                let index = tested.count
                tested.append(endpoint)
                inFlight.insert(key(endpoint))
                let task = Task {
                    let ok = await answer(within: within) { await probe(endpoint) }
                    sink.yield(.tested(index: index, ok: ok))
                    return ok
                }
                if counts { counted.append((endpoint, task)) }
            }
        }

        var listing = listed != nil
        var gateway: [Endpoint] = []
        if let listed {
            Task {
                sink.yield(.listed(await firstList(within: timeout, listed)))
            }
        }
        test(fresh, within: timeout, counts: true)
        var skippedTested = false
        var iterator = events.makeAsyncIterator()
        while true {
            let answered = results.filter { $0.1 }.count
            let settled = !listing && gateway.allSatisfy { done($0) }
            if settled && answered >= count { break }
            if !skippedTested && !listing && answered + inFlight.count < count {
                skippedTested = true
                test(skipped, within: timeout, counts: true)
            }
            if inFlight.isEmpty && !listing { break }
            guard let event = await iterator.next() else { break }
            switch event {
            case .listed(let servers):
                listing = false
                gateway = servers
                test(servers, within: left(), counts: false)
            case .tested(let index, let ok):
                inFlight.remove(key(tested[index]))
                results.append((tested[index], ok))
            }
        }

        let all = counted
        Task {
            var outcomes: [(Endpoint, Bool)] = []
            for (endpoint, test) in all { outcomes.append((endpoint, await test.value)) }
            record(updatedSkipList(failedAt, results: outcomes, now: now))
        }
        let answered = results.filter { $0.1 }.map { $0.0 }
        let isGateway = { (endpoint: Endpoint) in gateway.contains { key($0) == key(endpoint) } }
        var picked: [Endpoint] = []
        for endpoint in answered.filter(isGateway) + answered.filter({ !isGateway($0) }) + fresh + skipped
        where picked.count < count && !picked.contains(where: { key($0) == key(endpoint) }) {
            picked.append(endpoint)
        }
        return picked
    }

    // MARK: - The gateway's list (James, 2026-11-28: "The gateway's list")
    //
    // retichat.com lists the public servers the house gateway is connected to
    // (Reticulum-post GatewayServers): a phone on one of them reaches our node
    // through the gateway in one step. Android: DefaultEndpointManager.

    /// More than the gateway holds (it holds two), as retichat.com allows.
    static let maxListed = 8

    /// GET /v1/servers's answer, `{"servers": [{"host": …, "port": …}, …]}`:
    /// at most `maxListed`, each a plain host (letters, digits, dots, hyphens,
    /// an IPv6 address's colons) with a port, without repeats; anything else
    /// gives none. Android: DefaultEndpointManager.parseServers.
    static func parseServers(_ data: Data) -> [Endpoint] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["servers"] as? [Any] else { return [] }
        var servers: [Endpoint] = []
        for item in list where servers.count < maxListed {
            guard let server = item as? [String: Any],
                  let host = (server["host"] as? String)?.lowercased(),
                  let number = server["port"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == Double(number.intValue),
                  (1...65535).contains(number.intValue),
                  (1...253).contains(host.count),
                  host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:".contains($0)) }),
                  !servers.contains(where: { $0.host == host && $0.port == number.intValue })
            else { continue }
            servers.append((host: host, port: number.intValue))
        }
        return servers
    }

    /// The skip list after a start's tests: expired entries dropped, and, if
    /// any backbone answered, each that failed marked `now` and each that
    /// answered cleared. With none answering the device was offline, which
    /// says nothing about the backbones.
    static func updatedSkipList(_ failedAt: [String: Double], results: [(Endpoint, Bool)], now: Double) -> [String: Double] {
        var next = failedAt.filter { now - $0.value >= 0 && now - $0.value < skipSeconds }
        guard results.contains(where: { $0.1 }) else { return next }
        for (endpoint, ok) in results {
            next[key(endpoint)] = ok ? nil : now
        }
        return next
    }

    /// `probe`'s answer, or false once `timeout` has passed.
    static func answer(within timeout: TimeInterval, _ probe: @escaping () async -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            let first = FirstAnswer(continuation)
            Task { first.give(await probe()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                first.give(false)
            }
        }
    }

    /// `fetch`'s list, or none once `timeout` has passed. Not one generic
    /// helper shared with `answer`: Swift 6.3.3's optimiser crashes on a
    /// generic class like FirstAnswer in a Release build (signal 11 in
    /// EarlyPerfInliner, on its deinit), so each has its own.
    static func firstList(within timeout: TimeInterval, _ fetch: @escaping () async -> [Endpoint]) async -> [Endpoint] {
        await withCheckedContinuation { continuation in
            let first = FirstList(continuation)
            Task { first.give(await fetch()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                first.give([])
            }
        }
    }

    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func give(_ ok: Bool) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: ok)
        }
    }

    private final class FirstList: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[Endpoint], Never>?

        init(_ continuation: CheckedContinuation<[Endpoint], Never>) {
            self.continuation = continuation
        }

        func give(_ servers: [Endpoint]) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: servers)
        }
    }
}
