//
//  DefaultEndpointManager.swift
//  Retichat
//
//  Curated default TCP endpoints shared with the Android app.
//  Keep this list in sync so fresh-start bootstrap behavior matches.
//

import Foundation
import Network

struct DefaultEndpointManager {
    static let endpoints: [(host: String, port: Int)] = [
        ("rns.noderage.org", 4242),
        ("rns.michmesh.net", 7822),
        ("world.reticulum.is", 3400),
        ("rmap.world", 4242),
        ("vjs.hu", 5858),
        ("202.61.243.41", 4965),
        ("45.77.109.86", 4965),
    ]

    static let fallbackEndpointCount = 3

    /// The servers the house gateway is connected to, which every Retichat
    /// connects to first (James, 2026-11-28: "The gateway's list";
    /// Reticulum-post GatewayServers). Same on Android.
    static let gatewayServersURL = URL(string: "https://retichat.com/reticulum/v1/servers")!

    // Use the same hard cap the rest of the stack treats as a real success.
    // If a public backbone cannot accept TCP within 5 seconds, it should not
    // be chosen as one of the default startup interfaces.
    private static let probeTimeoutSecs: TimeInterval = 5.0
    private static let probeQueue = DispatchQueue(
        label: "chat.retichat.default-endpoint.probe",
        qos: .utility
    )

    private final class ProbeContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<Bool, Never>

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func resume(_ success: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            continuation.resume(returning: success)
        }
    }

    /// Return a shuffled copy of the endpoint list.
    static func shuffled() -> [(host: String, port: Int)] {
        return endpoints.shuffled()
    }

    /// Pick the first endpoint, rotating from a shuffled copy.
    static func pick() -> (host: String, port: Int) {
        return endpoints.randomElement() ?? endpoints[0]
    }

    /// The backbones for this start: the shuffled list tested all at once,
    /// the first `fallbackEndpointCount` to accept a TCP connection
    /// (FallbackBackbones.pick). One that fails while another answers is
    /// skipped for 24 hours, unless the rest can't make up three; one that
    /// answers is cleared. Fewer answering are padded from the same order so
    /// startup still has fallback targets once the network comes back. The
    /// gateway's servers, fetched at the same time, come first when they
    /// answer; with no list the pick is as before.
    static func selectFallbackEndpoints() async -> [(host: String, port: Int)] {
        let prefs = UserPreferences.shared
        let started = Date()
        let now = started.timeIntervalSince1970
        let failedAt = prefs.backboneSkipList
        let skipped = endpoints.filter { FallbackBackbones.isSkipped(failedAt, $0, now: now) }
        let picked = await FallbackBackbones.pick(
            order: shuffled(),
            failedAt: failedAt,
            now: now,
            timeout: probeTimeoutSecs,
            count: fallbackEndpointCount,
            probe: { await probeConnectability(of: $0, timeoutSecs: probeTimeoutSecs) },
            record: { next in
                prefs.backboneSkipList = next
                if Set(next.keys) != Set(failedAt.keys) {
                    print("[DefaultEndpoint] skipped for 24 h after a failed test: \(next.keys.sorted().joined(separator: ", "))")
                }
            },
            listed: { await fetchGatewayServers() })
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        print("[DefaultEndpoint] picked \(picked.map(FallbackBackbones.key).joined(separator: ", ")) in \(ms) ms"
              + (skipped.isEmpty ? "" : "; skipped (failed before): \(skipped.map(FallbackBackbones.key).joined(separator: ", "))"))
        return picked
    }

    private static let gatewayServersSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = probeTimeoutSecs
        configuration.timeoutIntervalForResource = probeTimeoutSecs
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// The gateway's servers, from retichat.com: none when the answer is not
    /// that list, and the log says why. The request carries nothing about the
    /// phone.
    private static func fetchGatewayServers() async -> [(host: String, port: Int)] {
        var request = URLRequest(url: gatewayServersURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await gatewayServersSession.data(for: request)
        } catch {
            print("[DefaultEndpoint] the gateway's servers: no answer from retichat.com (\(error.localizedDescription))")
            return []
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            print("[DefaultEndpoint] the gateway's servers: retichat.com answered HTTP \(status)")
            return []
        }
        let servers = FallbackBackbones.parseServers(data)
        print("[DefaultEndpoint] the gateway's servers: \(servers.isEmpty ? "none" : servers.map(FallbackBackbones.key).joined(separator: ", "))")
        return servers
    }

    private static func probeConnectability(of endpoint: (host: String, port: Int), timeoutSecs: TimeInterval) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else { return false }

        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
            let result = ProbeContinuationBox(continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.cancel()
                    result.resume(true)
                case .failed(_), .cancelled:
                    result.resume(false)
                default:
                    break
                }
            }

            connection.start(queue: probeQueue)
            probeQueue.asyncAfter(deadline: .now() + timeoutSecs) {
                connection.cancel()
                result.resume(false)
            }
        }
    }
}
