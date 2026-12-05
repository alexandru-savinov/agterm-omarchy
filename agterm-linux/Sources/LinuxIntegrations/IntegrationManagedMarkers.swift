import Foundation
import agtermCore

enum ShellRCManagedState: Equatable, Sendable {
    case absent
    case installed
    case malformed
}

enum LifecyclePlugin {
    private static let checksumLine = "\n// agterm plugin checksum: "

    // The installer stamps the exact bundled bytes so an older, unedited install can still be
    // recognized on upgrade. The checksum detects edits; it is not an authentication mechanism.
    static func seal(_ bundled: String) -> String {
        bundled + checksumLine + checksum(bundled) + "\n"
    }

    static func isCurrent(_ existing: String, bundled: String) -> Bool {
        existing.utf8.elementsEqual(bundled.utf8) || existing.utf8.elementsEqual(seal(bundled).utf8)
    }

    static func isOwned(_ existing: String, bundled: String) -> Bool {
        isOwned(existing, marker: String(bundled.firstHookLine), bundled: bundled)
    }

    static func isOwned(_ existing: String, marker: String, bundled: String?) -> Bool {
        guard existing.firstHookLine == marker else { return false }
        if let bundled, isCurrent(existing, bundled: bundled) { return true }
        if let stamp = existing.range(of: checksumLine, options: .backwards) {
            let original = String(existing[..<stamp.lowerBound])
            return existing[stamp.upperBound...] == checksum(original) + "\n"
        }
        // The only shipped plugin body superseded before Linux started stamping installs.
        return marker == AgentHooksInstall.OpenCode.marker(version: .v1)
            && existing.utf8.count == 7772 && checksum(existing) == "95fc8abcccb5a5f6"
    }

    private static func checksum(_ contents: String) -> String {
        var digest = StableDigest()
        digest.add(contents)
        return digest.hex
    }
}

/// Marker checks used by the Linux Settings planner and status rows.
enum IntegrationManagedMarkers {
    static func shellRCState(
        existing: String,
        scriptDir: String,
        scriptName: String = AgentHooksInstall.integrationRelativePath
    ) -> ShellRCManagedState {
        let lines = existing.components(separatedBy: "\n")
        let expected = [
            AgentHooksInstall.rcMarkerBegin,
            "source \(AgentHooksInstall.shellQuote(scriptDir + "/" + scriptName))",
            AgentHooksInstall.rcMarkerEnd,
        ]
        if lines.count >= expected.count {
            for index in 0...(lines.count - expected.count)
            where Array(lines[index..<(index + expected.count)]) == expected {
                return .installed
            }
        }
        let carriesManagedText = existing.contains(AgentHooksInstall.rcMarkerBegin)
            || existing.contains(AgentHooksInstall.rcMarkerEnd)
            || existing.contains(expected[1])
        return carriesManagedText ? .malformed : .absent
    }

    static func codexBlockIsCurrent(existing: String, scriptDir: String) -> Bool {
        AgentHooksInstall.configureCodexConfig(existing: existing, scriptDir: scriptDir, install: true) == .unchanged
    }
}
