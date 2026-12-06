import Foundation
import agtermCore
#if canImport(CryptoKit)
import CryptoKit
#endif

enum SharedHookAssetHistory {
    // SHA-256 of the original resource bytes, keyed by bundle-relative path. When changing a
    // shipped script, retain its digest here so installations can still upgrade it.
    private static let shippedDigests: [String: Set<String>] = [
        "agterm-agent-status.sh": [
            "21dee43113d3662cfd6cffd94d4ad55586fe877d4037462892b19826bdf65df1", // linux-v0.24.0
            "00f5511d8623f180dc71809b7c9af862507d865218f162f0ac5573038ff9fb87", // linux-v0.12.1
        ],
        "agterm-claude-status.sh": [
            "f51052d708e4f0b2bdc1ae08bf307412365e37c2581f63ec57a89b7b696181de", // linux-v0.41.1
            "5e5e61234ca4f1bed6121b52487db8461d74632d822784c88bbd6318c8c0e017", // linux-v0.32.0
        ],
        "agterm-codex-status.sh": [
            "a7c78f4113793ed85dd20b916a042f5045f90cdf7946f821083cdc00d7bb81b6", // linux-v0.43.0
            "d50fd5a5cf276a119e407eda2cbf34108b5e8519ac7a46fa306ef19cde68acd0", // linux-v0.41.1
            "224fbc5f1e976eabc9562e78dc0d6f969bf3cc5fd529ff72639b5b8d3991d956", // linux-v0.33.1
            "4fb9edf21ed2a047d4c090aeb9379c717efbb84a550461958e17da5603379102", // linux-v0.26.1
            "bc063cbac4a92e5b52f2e16b9e88b69cc4d826271eb11c07525fe32fa106da4a", // linux-v0.24.0
            "73e00fbde266b918dc93ad9a181ba76d3223433b32a05d19093bc95fba5ca7ca", // linux-v0.16.1
            "bf00b60689f1df61e7f0b5b73bad72bd2933a3ee5d5bf0cbb19c7204de058973", // linux-v0.12.1
        ],
        "shell/integration.sh": [
            "5c346f467a89de46c3b9b612abc2012c039506dc85390d674b7d8fb871bc5951", // linux-v0.33.1
            "cd929ac9bbdc1ca77077aaa823ae60c8a8e8985d026764aa8d89b8a268eb199c", // linux-v0.24.0
            "a0bf8b96790c268e72f06e703dabd5bc372b3cf1beb15cfa3677bb35abef5014", // linux-v0.16.1
            "5c42aa41881ab3c29fd2fba11511cc734c070c5dd467cec400e0cd81e842c6a1", // linux-v0.13.0
            "e918b3a4f87480e9c64982fcc1530d598d591b911a9556284d41234768a185c6", // linux-v0.11.0
        ],
        "shell/integration.fish": [
            "f9c62ef4fc9d991b3146a898eab694660444875a6380a154577247a39b3c03df", // linux-v0.24.0
            "098c08dca00c3cfc77ee568d2e4b75074935fb76dfbb58680fe3e622a9a4ae0f", // linux-v0.16.1
            "ff45fd8fd0e61159d30946bee19c3ed3001260f62cffa3668ae903ef7e1f03f0", // linux-v0.13.0
            "410f452e2dbfa2b0ee98570c964a762855db23e1827a98ec02c159f03c056dbe", // linux-v0.11.0
        ],
        "codex-notify.sh": [
            "2226bfb7f03d7b82760b5c209348fc9d512520762633216eb0b775847576dc06", // linux-v0.11.0
        ],
    ]

    static func contains(_ bytes: Data, at relativePath: String) -> Bool {
        guard let allowed = shippedDigests[relativePath], let digest = sha256(bytes) else { return false }
        return allowed.contains(digest)
    }

    private static func sha256(_ bytes: Data) -> String? {
        #if canImport(CryptoKit)
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        guard let result = try? ForegroundSpawn.captureSmallOutput(["/usr/bin/sha256sum"], input: bytes, environment: [:]),
              result.outcome == .exited(0) else { return nil }
        return String(decoding: result.output, as: UTF8.self).split(separator: " ").first.map(String.init)
        #endif
    }
}
