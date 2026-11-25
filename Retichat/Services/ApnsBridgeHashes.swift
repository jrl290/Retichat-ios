//
//  ApnsBridgeHashes.swift
//  Retichat
//
//  Optional destination hashes for the APNs push bridge, loaded from a
//  local PushBridgeConfig.plist bundled only in private/release builds.
//

import Foundation

enum ApnsBridgeHashes {
    private enum Key {
        /// Hash of the push bridge's `rfed.push` destination (RFed-spec-next
        /// RFed.md §6.4): where the token is registered in the new form, and
        /// the bridge a relay goes through.
        static let pushBridgeHex = "PushBridgeAddress"
    }

    /// The push bridge's `rfed.push` address, nil when none is configured.
    static var pushBridge: Data? {
        validatedHex(for: Key.pushBridgeHex).flatMap { Data(hexString: $0) }
    }

    private static let config: [String: String] = {
        guard let url = Bundle.main.url(forResource: "PushBridgeConfig", withExtension: "plist"),
              let dict = NSDictionary(contentsOf: url) as? [String: String] else {
            return [:]
        }
        return dict
    }()

    private static func validatedHex(for key: String) -> String? {
        guard let value = config[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.count == 32,
              value.allSatisfy({ "0123456789abcdefABCDEF".contains($0) }) else {
            return nil
        }
        return value.lowercased()
    }
}
