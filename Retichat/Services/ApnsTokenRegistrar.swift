//
//  ApnsTokenRegistrar.swift
//  Retichat
//
//  Registers this device's APNs token with the push bridge in the form of
//  RFed-spec-next RFed.md §6.4: `/register [token, env]` at the bridge's
//  `rfed.push`, on a link identified with the alias (RfedNotifyRegistrar),
//  answered `[true]`. The bridge knows the device only by the alias's wake
//  address, never by its Device Address.
//
//  Before the first registration in the new form the token is removed in
//  today's form (§11.4): one packet of `{"subscriber_hash": Device Address}`
//  to the bridge's old removal address, `apns.unregister`, with Reticulum's
//  proof asked for. The new form waits for that proof. A removal that is not
//  proved is written in the log and sent once more at the next start, never
//  on a timer, never twice in one run, and never a third time (James,
//  2026-11-24: "Yes, at next start"; RFed.md item 23, "the one re-send
//  decided for that send").
//
//  Registration is attempted at each service start and whenever the APNs
//  token changes. The bridge's address comes from PushBridgeConfig.plist
//  (`PushBridgeAddress`); without it, push registration is off.
//

import Foundation
import CryptoKit

final class ApnsTokenRegistrar {
    static let shared = ApnsTokenRegistrar()

    private let prefs  = UserPreferences.shared

    /// What this run registered (token tag, environment, bridge), and
    /// whether a step is under way, so a second ask while one runs is taken
    /// up after it rather than run beside it.
    @MainActor private var registered: String?
    @MainActor private var inFlight = false
    @MainActor private var askedAgain: Data?
    /// The old-form removal went in this run: it goes at most once a run.
    @MainActor private var removalSentThisRun = false

    private init() {}

    // MARK: - Public API

    /// Call after the service starts (and the identity is known), and
    /// whenever the APNs token changes. `subscriberHash` is the Device
    /// Address, which only the old-form removal names.
    @MainActor
    func registerIfNeeded(subscriberHash: Data) {
        let apnsToken = prefs.apnsDeviceToken
        guard !apnsToken.isEmpty else { return }
        guard let bridge = ApnsBridgeHashes.pushBridge else {
            print("[APNsRegistrar] PushBridgeConfig.plist has no PushBridgeAddress; no push registration")
            return
        }
        let alias = RfedNotifyRegistrar.shared.aliasHandle
        guard alias != 0 else {
            print("[APNsRegistrar] no alias this run: no push registration")
            return
        }
        guard !inFlight else {
            askedAgain = subscriberHash
            return
        }
        let env = Self.currentApsEnvironment()
        // The token itself stays out of the key, which is logged.
        let tokenTag = SHA256.hash(data: Data(apnsToken.utf8)).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(tokenTag)/\(env)/\(bridge.hexString.prefix(8))"
        guard registered != key else { return }

        guard prefs.rfedOldTokenRemovalDone else {
            // §11.4: today's removal first, proved by the bridge. It goes at a
            // start, and once more at the next start when it was not proved,
            // never again and never twice in one run (item 23: "the one
            // re-send decided for that send"). Not proved at the second start
            // either, the token goes in the new form all the same (James,
            // 2026-11-24: "Yes, register anyway"): a phone that could not
            // reach the bridge at both starts would otherwise get no pushes.
            guard !removalSentThisRun else { return }
            inFlight = true
            let went = RfedProtocol.oldTokenRemoval(bridge: bridge, apple: true, device: subscriberHash) { proved in
                Task { @MainActor in
                    self.inFlight = false
                    if proved {
                        self.prefs.rfedOldTokenRemoved = true
                        print("[APNsRegistrar] the bridge proved the token's old-form removal: registering it in the new form")
                        self.registerIfNeeded(subscriberHash: subscriberHash)
                    } else if self.prefs.rfedOldTokenRemovalSends < 2 {
                        print("[APNsRegistrar] the token's old-form removal was not proved: it goes once more at the next start, and the new form waits for its proof")
                        self.takeAskedAgain()
                    } else {
                        print("[APNsRegistrar] the token's old-form removal was not proved at its second start either: it is not sent again, and the token goes in the new form all the same")
                        self.registerIfNeeded(subscriberHash: subscriberHash)
                    }
                }
            }
            if went {
                removalSentThisRun = true
                prefs.rfedOldTokenRemovalSends += 1
                print("[APNsRegistrar] the token's old-form removal sent (start \(prefs.rfedOldTokenRemovalSends) of at most 2)")
            } else {
                inFlight = false
                print("[APNsRegistrar] the token's old-form removal could not be sent yet (\(RetichatBridge.shared.rnsLastError() ?? "unknown error")): it goes once the bridge is heard")
                waitForBridge(bridge, subscriberHash: subscriberHash)
            }
            return
        }
        if !prefs.rfedOldTokenRemoved {
            print("[APNsRegistrar] the token's old-form removal went at two starts with no proof: the token goes in the new form all the same")
        }
        inFlight = true
        let went = RfedProtocol.bridgeToken(bridge: bridge, alias: alias, token: apnsToken, environment: env) { json in
            Task { @MainActor in
                self.inFlight = false
                let reply = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                if reply["ok"] as? Bool == true {
                    self.registered = key
                    print("[APNsRegistrar] the bridge holds the token (\(key))")
                    RfedNotifyRegistrar.shared.tokenRegistered(at: bridge)
                } else {
                    print("[APNsRegistrar] the bridge did not take the token: \(reply["reason"] as? String ?? "no answer"); the next start sends it")
                }
                self.takeAskedAgain()
            }
        }
        if !went {
            inFlight = false
            print("[APNsRegistrar] the token could not be sent to the bridge yet (\(RetichatBridge.shared.rnsLastError() ?? "unknown error")): it goes once the bridge is heard")
            waitForBridge(bridge, subscriberHash: subscriberHash)
        }
    }

    /// The bridge's path or key is not known yet: once both are (an event of
    /// ConnectionStateManager's essential paths, whose list has the bridge's
    /// rfed.push), this asks again. Not a retry: nothing went.
    @MainActor
    private func waitForBridge(_ bridge: Data, subscriberHash: Data) {
        ConnectionStateManager.shared.setEssentialDestinationReadyHandler(destHash: bridge) { [weak self] in
            ConnectionStateManager.shared.setEssentialDestinationReadyHandler(destHash: bridge, handler: nil)
            self?.registerIfNeeded(subscriberHash: subscriberHash)
        }
        _ = RetichatBridge.shared.transportRequestPath(destHash: bridge)
    }

    @MainActor
    private func takeAskedAgain() {
        guard let subscriberHash = askedAgain else { return }
        askedAgain = nil
        registerIfNeeded(subscriberHash: subscriberHash)
    }

    // MARK: - The environment
    //
    // The `env` tells the bridge which APNs gateway issued the token.
    // Tokens are gateway-scoped: a sandbox token sent through the production
    // gateway returns BadDeviceToken (and vice-versa).  Xcode rewrites the
    // signed `aps-environment` entitlement based on the provisioning profile
    // (development → "development" → sandbox APNs; distribution → "production"
    // → prod APNs), so reading the *runtime* entitlement is the source of
    // truth — not the static value baked into the .entitlements file.

    /// Returns "sandbox" or "production" based on the runtime
    /// `aps-environment` entitlement embedded in this code-signed binary.
    /// Falls back to `#if DEBUG` heuristic if the entitlement cannot be read.
    static func currentApsEnvironment() -> String {
        // The `SecTask*` APIs aren't available in the public iOS / Mac
        // Catalyst SDK, so instead we parse `embedded.mobileprovision`
        // (present in development, ad-hoc, enterprise, and TestFlight
        // builds). The provisioning profile carries the same
        // `aps-environment` value Apple uses to bind the device token to a
        // specific APNs gateway.
        //
        // App Store distribution builds ship without an embedded profile;
        // those are always production.
        if let url = Bundle.main.url(forResource: "embedded",
                                     withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let env = parseApsEnvironment(fromMobileProvision: data) {
            if env == "development" { return "sandbox" }
            if env == "production"  { return "production" }
        }
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    /// Extracts the `aps-environment` value from a CMS-wrapped
    /// `embedded.mobileprovision` blob without needing the Security
    /// framework's CMS decoder.  The signed blob contains a plain XML plist
    /// between the literal markers `<?xml` … `</plist>`; we slice that out
    /// and feed it to PropertyListSerialization.
    private static func parseApsEnvironment(fromMobileProvision data: Data) -> String? {
        guard
            let openRange  = data.range(of: Data("<?xml".utf8)),
            let closeRange = data.range(
                of: Data("</plist>".utf8),
                options: [],
                in: openRange.upperBound..<data.endIndex
            )
        else { return nil }

        let plistData = data.subdata(in: openRange.lowerBound..<closeRange.upperBound)
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil
            ) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any],
            let env = entitlements["aps-environment"] as? String
        else { return nil }
        return env
    }

}


