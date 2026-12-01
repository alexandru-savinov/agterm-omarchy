import Foundation
import agtermCore

package let linuxPreferencesChord = Chord(mods: [.control], key: ",")

package func isLinuxReservedChord(_ chord: Chord) -> Bool {
    isReservedMonitorChord(chord) || chord == linuxPreferencesChord
}

private let linuxKeymapDefaults = Dictionary(uniqueKeysWithValues: BuiltinAction.allCases.compactMap { action in
    action.linuxDefaultChord.map { (action, $0) }
})

package func loadLinuxKeymap(configDirectory: URL) -> (keymap: Keymap, diagnostics: [KeymapDiagnostic]) {
    KeymapStore(configDirectory: configDirectory).load(parse: parseLinuxKeymap)
}

package func parseLinuxKeymap(_ text: String) -> (keymap: Keymap, diagnostics: [KeymapDiagnostic]) {
    parseKeymap(text, platformDefaults: linuxKeymapDefaults, additionalReservedChords: [linuxPreferencesChord])
}

package extension BuiltinAction {
    var linuxDefaultChord: Chord? {
        switch self {
        case .newWindow: return Chord(mods: [.control, .shift], key: "n")
        case .newWorkspace: return Chord(mods: [.control, .shift], key: "w")
        case .newSession: return Chord(mods: [.control, .shift], key: "t")
        case .openDirectory: return Chord(mods: [.control, .shift], key: "o")
        case .closeSession: return Chord(mods: [.control, .shift], key: "q")
        case .toggleSplit: return Chord(mods: [.control, .shift], key: "d")
        case .dashboard: return Chord(mods: [.control, .shift], key: "m")
        case .toggleScratch: return Chord(mods: [.control, .shift], key: "j")
        case .toggleSearch: return Chord(mods: [.control, .shift], key: "f")
        case .toggleSidebar: return Chord(mods: [.control, .shift], key: "s")
        case .toggleFlag: return Chord(mods: [.control, .shift], key: "g")
        case .quickTerminal: return Chord(mods: [.control], key: "`")
        case .sessionPalette: return Chord(mods: [.control], key: "p")
        case .commandPalette: return Chord(mods: [.control, .shift], key: "p")
        // Ctrl+Shift+O belongs to Open Directory on Linux. Keep the custom-command palette keyless so
        // restoring a reserved Open Directory override cannot create a default-vs-default collision.
        case .customCommandPalette: return nil
        case .attachRemote: return Chord(mods: [.control, .shift], key: "r")
        case .toggleOverlay: return Chord(mods: [.control, .option], key: "j")
        case .showAttention: return Chord(mods: [.control, .shift], key: "i")
        default: return nil
        }
    }
}
