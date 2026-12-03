import Foundation
import agtermCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

enum KeymapWriteStep: String, CaseIterable {
    case backupStaged, backupPublished, beforePublish, published
}

enum IntegrationFilesystem {
    private static let hookArchiveName = ".agterm-previous"
    private static let hookWrappers = [AgentHooksInstall.wrapperName, AgentHooksInstall.codexWrapperName]
    private static let bakedCLIMarker = "# >>> agterm agtermctl path (installer-baked) >>>"
    private static let bakedCLIAssignment = "[ -n \"${AGTERMCTL:-}\" ] || AGTERMCTL="
    private static let hookAliasHopLimit = 40
    private static let hookPluginPaths = [AgentHooksInstall.piExtensionRelativePath]
        + AgentHooksInstall.OpenCode.Version.allCases.map { AgentHooksInstall.OpenCode.relativePath(version: $0) }
    private static let hookPluginEntries = Set(hookPluginPaths.flatMap { [$0, AgentHooksInstall.backupPath(for: $0)] })

    static func validate(_ operation: IntegrationOperation) throws {
        switch operation {
        case .validate(let path, let expected):
            try check(URL(fileURLWithPath: path), expected: expected)
        case .editKeymap(let edit):
            try validateKeymapEdit(edit)
        case .replaceDirectory(let source, let destination, let displayPath, let expectedSource,
                               let expectedDestination, let expectedDisplayPath, _, let hookPaths):
            try check(URL(fileURLWithPath: source, isDirectory: true), expected: expectedSource)
            try check(URL(fileURLWithPath: destination, isDirectory: true), expected: expectedDestination)
            try check(URL(fileURLWithPath: displayPath, isDirectory: true), expected: expectedDisplayPath)
            if let conflict = hookAssetAliasConflict(destination: destination, paths: hookPaths) {
                throw IntegrationServiceError.conflicts([conflict])
            }
        case .writeText(let path, let target, _, _, let expectedPath, let expectedTarget,
                        let expectedBackup, let protectedWrite):
            try validateWrite((path, expectedPath), (target, expectedTarget), expectedBackup,
                              protectedWrite: protectedWrite)
        case .removeFile(let path, let target, let expected, let expectedBackup, let freshBackupName):
            try validateWrite((path, expected), (target, expected), expectedBackup, protectedWrite: true, backupName: freshBackupName)
        case .copyFile(let source, let path, let target, let expectedSource, let expectedPath,
                       let expectedTarget):
            try check(URL(fileURLWithPath: source), expected: expectedSource)
            try check(URL(fileURLWithPath: path), expected: expectedPath)
            try check(URL(fileURLWithPath: target), expected: expectedTarget)
        case .symlink(let path, let target, let expectedPath, let expectedTarget):
            try check(URL(fileURLWithPath: path), expected: expectedPath)
            try check(URL(fileURLWithPath: target), expected: expectedTarget)
        }
    }

    static func fingerprint(_ url: URL, contents: Data? = nil) -> FileFingerprint {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else {
            return .missing
        }
        let type = attrs[.type] as? FileAttributeType
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        if type == .typeSymbolicLink {
            let target = (try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? "unreadable"
            return FileFingerprint(value: "link:\(target)")
        }
        if type == .typeDirectory {
            let entries = (try? fm.subpathsOfDirectory(atPath: url.path))?.sorted() ?? []
            var digest = StableDigest()
            digest.add("directory:\(mode)")
            for entry in entries {
                digest.add(entry)
                digest.add(fingerprint(url.appendingPathComponent(entry)).value)
            }
            return FileFingerprint(value: "dir:\(digest.hex)")
        }
        guard type == .typeRegular else {
            return FileFingerprint(value: "item:\(type?.rawValue ?? "unknown"):\(mode)")
        }
        guard let data = contents ?? (try? Data(contentsOf: url)) else {
            return FileFingerprint(value: "unreadable")
        }
        return regularFingerprint(mode: mode, data: data)
    }

    static func regularFingerprint(mode: Int, data: Data) -> FileFingerprint {
        var digest = StableDigest()
        digest.add("file:\(mode)")
        digest.add(data)
        return FileFingerprint(value: "file:\(digest.hex)")
    }

    static func isDanglingSymbolicLink(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeSymbolicLink
            && !FileManager.default.fileExists(atPath: url.path)
    }

    static func resolvedWriteTarget(_ url: URL) -> URL {
        resolvingExistingAncestors(of: url)
    }

    static func resolvedDirectoryTarget(_ url: URL) -> URL {
        resolvingExistingAncestors(of: url)
    }

    /// A stable lexical path to validate when a missing destination is reached through a symlinked
    /// ancestor. Validating the missing leaf again after its shared target was installed would turn a
    /// deliberate alias into a false stale-plan failure; the existing alias anchor itself is the state
    /// whose identity must remain unchanged.
    static func validationAnchor(for url: URL) -> URL {
        nearestExistingAncestor(of: url)
    }

    /// `URL.resolvingSymlinksInPath()` leaves the whole path lexical when its leaf does not exist.
    /// Resolve the nearest existing ancestor first, then restore the missing suffix so aliases such as
    /// `~/.claude -> shared-agent-home` deduplicate new descendants before a plan is applied.
    private static func resolvingExistingAncestors(of url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var suffix: [String] = []
        let existing = nearestExistingAncestor(of: ancestor)
        while ancestor != existing {
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in suffix { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL
    }

    private static func nearestExistingAncestor(of url: URL) -> URL {
        let fm = FileManager.default
        var ancestor = url.standardizedFileURL
        while (try? fm.attributesOfItem(atPath: ancestor.path)) == nil,
              ancestor.path != "/" {
            ancestor.deleteLastPathComponent()
        }
        return ancestor
    }

    static func directoryMatches(source: URL, destination: URL, bakedCLI: String?) -> Bool {
        let fm = FileManager.default
        guard itemType(source) == .typeDirectory, itemType(destination) == .typeDirectory,
              var sourceEntries = try? fm.subpathsOfDirectory(atPath: source.path).sorted(),
              var destinationEntries = try? fm.subpathsOfDirectory(atPath: destination.path).sorted() else { return false }
        if bakedCLI != nil {
            sourceEntries.removeAll(where: hookPluginEntries.contains)
            // The safety check already accepted any carried entries. Only active bundled assets
            // determine whether the shared tree needs an upgrade.
            let activeEntries = Set(sourceEntries)
            destinationEntries = destinationEntries.filter(activeEntries.contains)
        }
        guard sourceEntries == destinationEntries else { return false }

        for relative in sourceEntries {
            let sourceItem = source.appendingPathComponent(relative)
            let destinationItem = destination.appendingPathComponent(relative)
            guard itemType(sourceItem) == itemType(destinationItem),
                  mode(sourceItem) == mode(destinationItem) else { return false }
            switch itemType(sourceItem) {
            case .typeDirectory:
                continue
            case .typeSymbolicLink:
                let sourceTarget = try? fm.destinationOfSymbolicLink(atPath: sourceItem.path)
                let destinationTarget = try? fm.destinationOfSymbolicLink(atPath: destinationItem.path)
                guard sourceTarget == destinationTarget else { return false }
            default:
                guard let sourceData = preparedData(at: sourceItem, relative: relative, bakedCLI: bakedCLI),
                      let destinationData = try? Data(contentsOf: destinationItem),
                      sourceData == destinationData else { return false }
            }
        }
        return true
    }

    static func hookAssetContentConflict(source: URL, destination: URL) -> String? {
        let fm = FileManager.default
        guard itemType(destination) != nil else { return nil }
        guard itemType(destination) == .typeDirectory,
              let destinationEntries = try? fm.subpathsOfDirectory(atPath: destination.path) else {
            return "Cannot inspect the shared hooks directory at \(destination.path)."
        }
        for relative in destinationEntries.sorted() {
            let item = destination.appendingPathComponent(relative)
            let bundled = source.appendingPathComponent(relative)
            guard mayCarryOrReplaceHookAsset(item, bundled: bundled, relative: relative) else {
                return "\(item.path) does not match a shipped hook asset or a supported backup. Move it before refreshing hooks."
            }
        }
        return nil
    }

    static func isOwnedHookWrapper(_ wrapper: URL, bundled: URL) -> Bool {
        itemType(wrapper) == .typeRegular
            && mayCarryOrReplaceHookAsset(wrapper, bundled: bundled, relative: AgentHooksInstall.wrapperName)
    }

    static func hookWrapperMatches(_ wrapper: URL, bundled: URL, bakedCLI: String) -> Bool {
        guard let expected = preparedData(at: bundled, relative: AgentHooksInstall.wrapperName, bakedCLI: bakedCLI) else {
            return false
        }
        return (try? Data(contentsOf: wrapper)) == expected
    }

    private static func mayCarryOrReplaceHookAsset(_ item: URL, bundled: URL, relative: String) -> Bool {
        let type = itemType(item)
        if hookPluginEntries.contains(relative) {
            // The agent installer owns these files. The shared refresh only carries them.
            return type == .typeRegular
        }
        if relative == hookArchiveName { return type == .typeDirectory }
        if relative.hasPrefix(hookArchiveName + "/") { return type == .typeRegular || type == .typeDirectory }
        let bundledType = itemType(bundled)
        if type == .typeDirectory { return bundledType == nil || bundledType == type }
        guard type == .typeRegular, !relative.hasSuffix(".bak"), bundledType == nil || bundledType == type,
              let bytes = try? Data(contentsOf: item) else { return false }
        let current = bundledType == .typeRegular ? try? Data(contentsOf: bundled) : nil
        if bytes == current { return true }
        let original = hookWrappers.contains(relative) ? unbakedWrapper(bytes) ?? bytes : bytes
        return original == current || SharedHookAssetHistory.contains(original, at: relative)
    }

    static func hookAssetAliasConflict(destination: String, paths: [HookAssetPath]) -> String? {
        for path in paths {
            guard let target = resolvedHookAlias(path.url)?.path else {
                return "Cannot resolve the symlink for \(path.url.path). Check for a loop or a chain longer than \(hookAliasHopLimit) hops."
            }
            guard target == destination || target.hasPrefix(destination + "/") else { continue }
            if let plugin = path.pluginRelativePath, target == destination + "/" + plugin { continue }
            return "\(path.url.path) resolves to \(target) inside the shared hooks directory. Move it or change its alias before refreshing hooks."
        }
        return nil
    }

    private static func resolvedHookAlias(_ url: URL) -> URL? {
        var target = resolvedWriteTarget(url)
        var remainingHops = hookAliasHopLimit
        // A dangling link can start resolving as soon as this refresh supplies a missing asset.
        while true {
            let anchor = nearestExistingAncestor(of: target)
            guard isDanglingSymbolicLink(anchor) else { return target }
            guard remainingHops > 0,
                  let link = try? FileManager.default.destinationOfSymbolicLink(atPath: anchor.path) else { return nil }
            remainingHops -= 1
            var resolved = URL(fileURLWithPath: link, relativeTo: anchor.deletingLastPathComponent())
            for component in target.pathComponents.dropFirst(anchor.pathComponents.count) {
                resolved.appendPathComponent(component)
            }
            target = resolvedWriteTarget(resolved)
        }
    }

    private static func carryHookState(from current: URL, to staged: URL, archive: String) throws {
        let fm = FileManager.default
        guard itemType(staged.appendingPathComponent(hookArchiveName)) == nil else {
            throw IntegrationServiceError.invalidResource("The hook bundle contains the reserved directory \(hookArchiveName).")
        }
        // Profile aliases can point to these paths, including an absent plugin awaiting installation.
        for relative in hookPluginEntries.sorted() {
            let stagedFile = staged.appendingPathComponent(relative)
            if itemType(stagedFile) != nil {
                guard itemType(stagedFile) == .typeRegular, resolvedWriteTarget(stagedFile).path == stagedFile.path else {
                    throw IntegrationServiceError.invalidResource("The bundled plugin is not a regular staged file: \(stagedFile.path)")
                }
                try fm.removeItem(at: stagedFile)
            }
        }
        guard itemType(current) == .typeDirectory else { return }

        let previous = staged.appendingPathComponent(archive, isDirectory: true)
        for relative in try fm.subpathsOfDirectory(atPath: current.path).sorted() {
            let original = current.appendingPathComponent(relative)
            let updated = staged.appendingPathComponent(relative)
            switch (itemType(original), itemType(updated)) {
            case (.typeDirectory, .typeDirectory):
                continue
            case (.typeDirectory, nil), (.typeRegular, nil):
                // Keep retired files at their original names for aliases from any profile.
                try installCopy(from: original, to: updated)
            case (.typeRegular, .typeRegular):
                guard try Data(contentsOf: original) != Data(contentsOf: updated) else { continue }
                if itemType(previous) == nil {
                    try fm.createDirectory(at: previous, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
                }
                let saved = previous.appendingPathComponent(relative)
                try fm.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: original, to: saved)
            default:
                throw IntegrationServiceError.conflicts(["Cannot carry \(original.path) into the refreshed hook directory."])
            }
        }
    }

    private static func hookTreeWasCarried(from displaced: URL, into live: URL, archive: String) throws -> Bool {
        guard itemType(displaced) == .typeDirectory, itemType(live) == .typeDirectory else { return false }
        for relative in try FileManager.default.subpathsOfDirectory(atPath: displaced.path).sorted() {
            let original = displaced.appendingPathComponent(relative)
            let current = live.appendingPathComponent(relative)
            let type = itemType(original)
            guard type == itemType(current) else { return false }
            if type == .typeDirectory { continue }
            guard type == .typeRegular else { return false }

            let bytes = try Data(contentsOf: original)
            if try Data(contentsOf: current) == bytes { continue }
            let saved = live.appendingPathComponent(archive).appendingPathComponent(relative)
            guard itemType(saved) == .typeRegular, resolvedWriteTarget(saved).path == saved.path,
                  try Data(contentsOf: saved) == bytes else { return false }
        }
        return true
    }

    static func read(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Recursively copy a bundled resource without ever preserving ownership.
    ///
    /// `FileManager.copyItem` applies the source's owner/group to each copied *directory* on Linux and
    /// turns the resulting `EPERM` into a fatal Cocoa 513 error, so a system-wide install
    /// (`/opt/agterm-linux`, root-owned) can never be copied into an unprivileged user's home: the
    /// recursive copy dies at the first subdirectory with "You don't have permission." Directories are
    /// therefore created by hand and only their `.posixPermissions` are applied — owner and group are
    /// never read and never written, which is what Darwin's `copyItem` degrades to for an unprivileged
    /// caller. (macOS is unaffected either way: its installers still use `copyItem` and were not
    /// changed here.)
    ///
    /// Everything else (regular files, symlinks including dangling ones, exotic types) still goes
    /// through per-item `copyItem`, which is ownership-safe: verified from a genuinely root-owned source
    /// as an unprivileged user, a regular file keeps its mode and a symlink is recreated as a symlink
    /// rather than resolved, both landing owned by the copying user. The bundled resource trees hold no
    /// symlinks today, so that leg is defensive.
    ///
    /// `applyMode` is an injectable seam so tests can pin both the ownership invariant and the
    /// mode-after-children ordering; production callers use the default. The mode is applied *after* the
    /// children are copied so a read-only source directory mode cannot block its own population.
    static func installCopy(
        from source: URL,
        to destination: URL,
        applyMode: (NSNumber, String) throws -> Void = { mode, path in
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
    ) throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: source.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            try fm.copyItem(at: source, to: destination)
            return
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        // `contentsOfDirectory(atPath:)` has no `.skipsHiddenFiles` option, so dotfiles cannot be
        // silently dropped the way the URL-returning overload could.
        for child in try fm.contentsOfDirectory(atPath: source.path).sorted() {
            try installCopy(from: source.appendingPathComponent(child),
                            to: destination.appendingPathComponent(child),
                            applyMode: applyMode)
        }
        guard let mode = attributes[.posixPermissions] as? NSNumber else {
            // Unreachable for a successfully stat'ed path on Linux; failing loudly beats silently
            // leaving the copy on the umask-derived `createDirectory` default.
            throw IntegrationServiceError.invalidResource(
                "The bundled resource directory reports no permissions: \(source.path)"
            )
        }
        try applyMode(mode, destination.path)
    }

    static func apply(
        _ operation: IntegrationOperation,
        copyTree: (URL, URL) throws -> Void = { source, destination in
            try IntegrationFilesystem.installCopy(from: source, to: destination)
        },
        keymapCheckpoint: (KeymapWriteStep) throws -> Void = { _ in },
        hookCheckpoint: HookFilesystemCheckpoint = { _ in }
    ) throws -> IntegrationOperationResult {
        switch operation {
        case .validate(let path, let expected):
            try check(URL(fileURLWithPath: path), expected: expected)
            return IntegrationOperationResult(action: "Verify", path: path, success: true,
                                              message: "previewed path is unchanged")
        case .replaceDirectory(let sourcePath, let destinationPath, _, _, let expected, _, let bakedCLI, _):
            let source = URL(fileURLWithPath: sourcePath, isDirectory: true)
            let destination = URL(fileURLWithPath: destinationPath, isDirectory: true)
            try validate(operation)
            if bakedCLI != nil, let conflict = hookAssetContentConflict(source: source, destination: destination) {
                throw IntegrationServiceError.conflicts([conflict])
            }
            let archive = bakedCLI.map { _ in "\(hookArchiveName)/\(UUID().uuidString)" }
            // Legacy installations are real, nonempty directories. Exchange both names in one
            // operation so aliases into the installed tree have a complete tree throughout.
            try publishItem(for: operation, at: destination, mode: expected.value == "missing" ? .exclusive : .exchange,
                            hookArchive: archive, checkpoint: hookCheckpoint) { staged in
                try copyTree(source, staged)
                if let bakedCLI, let archive {
                    try bakeCLIPath(bakedCLI, in: staged)
                    try carryHookState(from: destination, to: staged, archive: archive)
                }
            }
            return IntegrationOperationResult(action: "Copy", path: destinationPath, success: true,
                                              message: "installed bundled resources")

        case .editKeymap(let edit):
            try applyKeymapEdit(edit, checkpoint: keymapCheckpoint)
            if edit.contents == nil {
                return IntegrationOperationResult(action: "Remove", path: edit.path.path, success: true,
                                                  message: "removed profile-only keymap with backup")
            }
            return IntegrationOperationResult(action: "Write", path: edit.path.path, success: true,
                                              message: edit.expectedTarget == .missing ? "updated" : "updated with backup")

        case .writeText(let path, let target, let contents, let backup,
                        let expectedPath, let expectedTarget, let expectedBackup, let protectedWrite):
            let url = URL(fileURLWithPath: target)
            try validateWrite((path, expectedPath), (target, expectedTarget), expectedBackup,
                              protectedWrite: protectedWrite)
            let backupPath = backupURL(forTarget: target)
            var backedUp = false
            if protectedWrite {
                let directory = try ProtectedIntegrationDirectory(url.deletingLastPathComponent(), create: true,
                                                                  checkpoint: hookCheckpoint)
                let name = url.lastPathComponent
                let existing = try directory.read(name)
                try directory.check(existing, expected: expectedTarget, name: name)
                if backup, let existing {
                    try directory.write(existing.data, to: backupPath.lastPathComponent, preserving: existing,
                                        backup: true, checkpoint: hookCheckpoint)
                    backedUp = true
                } else if existing != nil {
                    // A first backup left by a stopped invocation may still need its name synced.
                    try directory.synchronize()
                }
                try directory.write(Data(contents.utf8), to: name, preserving: existing, checkpoint: hookCheckpoint) {
                    try validateHookTarget((path, expectedPath), (target, expectedTarget))
                    if existing != nil { try directory.requireUsableBackup(backupPath.lastPathComponent) }
                }
            } else {
                let existing = try read(url)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let mode = AgentHooksInstall.posixMode(ofFile: url.path)
                if backup, let existing {
                    try AgentHooksInstall.writeFile(existing, toPath: backupPath.path, posixMode: mode)
                    backedUp = true
                }
                try AgentHooksInstall.writeFile(contents, toPath: target, posixMode: mode)
            }
            return IntegrationOperationResult(action: "Write", path: path, success: true,
                                              message: backedUp ? "updated with backup" : "updated")

        case .removeFile(let path, let target, let expected, let expectedBackup, let freshBackupName):
            try validate(operation)
            let url = URL(fileURLWithPath: target)
            let directory = try ProtectedIntegrationDirectory(url.deletingLastPathComponent())
            let name = url.lastPathComponent
            let backupName = freshBackupName ?? backupURL(forTarget: target).lastPathComponent
            guard let existing = try directory.read(name) else { throw IntegrationServiceError.stalePlan(path) }
            try directory.check(existing, expected: expected, name: name)
            if expectedBackup != nil {
                try directory.write(existing.data, to: backupName,
                                    preserving: existing, backup: true, checkpoint: hookCheckpoint)
            } else {
                try directory.synchronize()
            }
            try directory.remove(name, expected: existing, backup: (backupName, freshBackupName != nil),
                                 checkpoint: hookCheckpoint) {
                try validateHookTarget((path, expected), (target, expected))
            }
            return IntegrationOperationResult(action: "Remove", path: path, success: true, message: "removed agterm hooks")

        case .copyFile(let sourcePath, let path, let targetPath, _, _, let expected):
            let source = URL(fileURLWithPath: sourcePath)
            let target = URL(fileURLWithPath: targetPath)
            try validate(operation)
            guard itemType(source) == .typeRegular else {
                throw IntegrationServiceError.invalidResource(
                    "The bundled Pi extension is not a regular file: \(source.path)"
                )
            }
            try publishItem(for: operation, at: target, mode: expected.value == "missing" ? .exclusive : .replace,
                            checkpoint: hookCheckpoint) { staged in
                try copyTree(source, staged)
            }
            return IntegrationOperationResult(action: "Copy", path: path, success: true,
                                              message: "installed bundled Pi extension")

        case .symlink(let path, let target, let expected, _):
            let url = URL(fileURLWithPath: path)
            try validate(operation)
            try publishItem(for: operation, at: url, mode: expected.value == "missing" ? .exclusive : .replace,
                            checkpoint: hookCheckpoint) { staged in
                try FileManager.default.createSymbolicLink(atPath: staged.path, withDestinationPath: target)
            }
            return IntegrationOperationResult(action: "Link", path: path, success: true,
                                              message: "linked to \(target)")
        }
    }

    private static func publishItem(
        for operation: IntegrationOperation, at destination: URL, mode: ProtectedIntegrationDirectory.RenameMode,
        hookArchive: String? = nil, checkpoint: HookFilesystemCheckpoint, stage: (URL) throws -> Void
    ) throws {
        let parent = resolvedDirectoryTarget(destination.deletingLastPathComponent())
        let directory = try ProtectedIntegrationDirectory(parent, create: true, checkpoint: checkpoint)
        let name = destination.lastPathComponent
        let staged = parent.appendingPathComponent(".\(name).agterm-new-\(UUID().uuidString)")
        let fm = FileManager.default
        var published = false
        defer {
            if !published { try? fm.removeItem(at: staged) }
        }

        try stage(staged)
        try synchronizeTree(at: staged)
        try checkpoint(.replacementStaged)
        try checkpoint(.beforePublish)
        try validate(operation)
        try directory.checkLocation()
        try directory.rename(staged.lastPathComponent, to: name, mode: mode)
        published = true
        try directory.syncPublication(checkpoint: checkpoint)
        if mode == .exchange {
            if let hookArchive, case .replaceDirectory(_, _, _, _, let expected, _, _, _) = operation {
                guard fingerprint(staged) == expected,
                      (try? hookTreeWasCarried(from: staged, into: destination, archive: hookArchive)) == true else {
                    throw IntegrationServiceError.conflicts([
                        "Could not verify all files after refreshing \(destination.path). The displaced directory was kept at \(staged.path)."
                    ])
                }
            }
            try fm.removeItem(at: staged)
            try directory.synchronize()
            try checkpoint(.discarded)
        }
    }

    /// Flush prepared file data and directory entries from the leaves up before the exchange.
    private static func synchronizeTree(at url: URL) throws {
        let type = itemType(url)
        if type == .typeSymbolicLink { return }
        if type == .typeDirectory {
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try synchronizeTree(at: child)
            }
        } else if type != .typeRegular {
            throw IntegrationServiceError.invalidResource("Cannot sync the staged resource at \(url.path).")
        }
        let directoryFlag = type == .typeDirectory ? O_DIRECTORY : 0
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | directoryFlag)
        guard fd >= 0 else { throw ProtectedIntegrationDirectory.posixError() }
        defer { close(fd) }
        try ProtectedIntegrationDirectory.synchronize(fd)
    }

    private static func check(_ url: URL, expected: FileFingerprint) throws {
        guard fingerprint(url) == expected else { throw IntegrationServiceError.stalePlan(url.path) }
    }

    private static func validateWrite(
        _ display: (path: String, fingerprint: FileFingerprint), _ target: (path: String, fingerprint: FileFingerprint),
        _ expectedBackup: FileFingerprint?, protectedWrite: Bool, backupName: String? = nil
    ) throws {
        try validateHookTarget(display, target, checkResolution: protectedWrite)
        let backup = backupName.map {
            URL(fileURLWithPath: target.path).deletingLastPathComponent().appendingPathComponent($0)
        } ?? backupURL(forTarget: target.path)
        if let expectedBackup {
            try check(backup, expected: expectedBackup)
        } else if protectedWrite, target.fingerprint.value != "missing" {
            let directory = try ProtectedIntegrationDirectory(backup.deletingLastPathComponent())
            try directory.requireUsableBackup(backup.lastPathComponent)
        }
    }

    private static func validateHookTarget(
        _ display: (path: String, fingerprint: FileFingerprint), _ target: (path: String, fingerprint: FileFingerprint),
        checkResolution: Bool = true
    ) throws {
        let displayURL = URL(fileURLWithPath: display.path)
        if checkResolution, resolvedWriteTarget(displayURL).path != target.path {
            throw IntegrationServiceError.stalePlan(display.path)
        }
        try check(displayURL, expected: display.fingerprint)
        try check(URL(fileURLWithPath: target.path), expected: target.fingerprint)
    }

    static func backupURL(forTarget target: String) -> URL {
        URL(fileURLWithPath: AgentHooksInstall.backupPath(for: target))
    }

    private static func validateKeymapSource(_ edit: KeymapFileEdit) throws {
        if edit.path.path != edit.target.path { try check(edit.path, expected: edit.expectedPath) }
        try check(edit.target, expected: edit.expectedTarget)
        guard resolvedDirectoryTarget(edit.path.deletingLastPathComponent()).path == edit.directoryTarget.path,
              resolvedWriteTarget(edit.path).path == edit.target.path else {
            throw IntegrationServiceError.stalePlan(edit.path.path)
        }
    }

    private static func validateKeymapEdit(_ edit: KeymapFileEdit) throws {
        if edit.expectedTarget != .missing { try check(edit.backup, expected: .missing) }
        try validateKeymapSource(edit)
    }

    private static func applyKeymapEdit(_ edit: KeymapFileEdit, checkpoint: (KeymapWriteStep) throws -> Void) throws {
        try validateKeymapEdit(edit)
        let parent = edit.target.deletingLastPathComponent()
        let directory = try ProtectedIntegrationDirectory(parent, create: edit.expectedTarget == .missing)
        let name = edit.target.lastPathComponent
        let backupName = edit.backup.lastPathComponent
        let existing = try directory.read(name)
        try directory.check(existing, expected: edit.expectedTarget, name: name)

        func publication(_ step: HookFilesystemStep) throws {
            if let keymapStep = KeymapWriteStep(rawValue: step.rawValue) { try checkpoint(keymapStep) }
        }
        guard let contents = edit.contents else {
            guard let existing else { throw IntegrationServiceError.stalePlan(edit.path.path) }
            try checkpoint(.beforePublish)
            try validateKeymapEdit(edit)
            try directory.checkLocation()
            guard try directory.read(name)?.matches(existing) == true else {
                throw IntegrationServiceError.stalePlan(edit.path.path)
            }
            try directory.moveVerified(name, to: backupName, expected: existing, checkpoint: publication)
            return
        }

        if let existing {
            try directory.write(existing.data, to: backupName, preserving: existing, backup: true, checkpoint: publication) {
                try validateKeymapEdit(edit)
            }
        }
        try directory.write(Data(contents.utf8), to: name, preserving: existing, checkpoint: publication) {
            try validateKeymapSource(edit)
            if let existing {
                guard let backup = try? directory.read(backupName), backup.data == existing.data,
                      backup.mode == existing.mode, !backup.sameInode(as: existing) else {
                    throw IntegrationServiceError.stalePlan(edit.backup.path)
                }
            }
        }
    }

    static func itemType(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
    }

    private static func mode(_ url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    private static func preparedData(at url: URL, relative: String, bakedCLI: String?) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard hookWrappers.contains(relative), let bakedCLI,
              let text = String(data: data, encoding: .utf8) else { return data }
        return Data(bakedCLIContents(bakedCLI, text: text).utf8)
    }

    private static func bakeCLIPath(_ tool: String, in destination: URL) throws {
        for name in hookWrappers {
            let url = destination.appendingPathComponent(name)
            guard itemType(url) == .typeRegular else {
                throw IntegrationServiceError.invalidResource("The bundled wrapper is not a regular file: \(url.path)")
            }
            let text = try String(contentsOf: url, encoding: .utf8)
            try AgentHooksInstall.writeFile(bakedCLIContents(tool, text: text), toPath: url.path,
                                            posixMode: AgentHooksInstall.posixMode(ofFile: url.path))
        }
    }

    private static func unbakedWrapper(_ bytes: Data) -> Data? {
        guard let text = String(data: bytes, encoding: .utf8) else { return nil }
        let start = text.hasPrefix("#!") ? text.firstIndex(of: "\n").map { text.index(after: $0) } : text.startIndex
        let prefix = bakedCLIMarker + "\n" + bakedCLIAssignment
        guard let start, text[start...].hasPrefix(prefix) else { return nil }
        let pathStart = text.index(start, offsetBy: prefix.count)
        // Match shellQuote's single quotes, including escaped apostrophes and embedded newlines.
        guard let quoted = text.range(of: #"'(?:[^']|'\\'')*'\n"#, options: [.regularExpression, .anchored],
                                      range: pathStart..<text.endIndex) else { return nil }
        let tool = text[quoted].dropFirst().dropLast(2).replacingOccurrences(of: "'\\''", with: "'")
        guard tool.hasPrefix("/"), !tool.utf8.contains(0) else { return nil }
        var original = text
        original.removeSubrange(start..<quoted.upperBound)
        // The caller checks the recovered template against the current bundle and shipped digests.
        guard Data(bakedCLIContents(tool, text: original).utf8) == bytes else { return nil }
        return Data(original.utf8)
    }

    private static func bakedCLIContents(_ tool: String, text: String) -> String {
        let block = [bakedCLIMarker, bakedCLIAssignment + AgentHooksInstall.shellQuote(tool)]
        var lines = text.components(separatedBy: "\n")
        if let index = lines.firstIndex(of: bakedCLIMarker) {
            lines.remove(at: index)
            if index < lines.count { lines.remove(at: index) }
        }
        let index = lines.first?.hasPrefix("#!") == true ? 1 : 0
        lines.insert(contentsOf: block, at: index)
        return lines.joined(separator: "\n")
    }
}

struct StableDigest {
    private var value: UInt64 = 14_695_981_039_346_656_037

    mutating func add(_ string: String) { add(Data(string.utf8)) }

    mutating func add(_ data: Data) {
        for byte in data {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
    }

    var hex: String { String(value, radix: 16) }
}
