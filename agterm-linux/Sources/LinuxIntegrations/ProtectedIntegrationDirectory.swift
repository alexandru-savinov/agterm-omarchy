import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

enum HookFilesystemStep: String, Sendable {
    case parentCreated, parentSynced
    case backupStaged, backupPublished, backupSynced
    case replacementStaged, beforePublish, beforeRemovalVerification, removalVerified
    case published, publicationSynced, discarded
}

typealias HookFilesystemCheckpoint = (HookFilesystemStep) throws -> Void

/// Keeps protected writes anchored to one open directory across validation and publication.
final class ProtectedIntegrationDirectory {
    enum RenameMode { case exclusive, replace, exchange }

    struct File {
        let data: Data
        let metadata: stat

        var mode: mode_t { metadata.st_mode & 0o7777 }
        var fingerprint: FileFingerprint { IntegrationFilesystem.regularFingerprint(mode: Int(mode), data: data) }

        func matches(_ other: Self) -> Bool {
            sameInode(as: other) && metadata.st_gid == other.metadata.st_gid && fingerprint == other.fingerprint
        }

        func sameInode(as other: Self) -> Bool {
            metadata.st_dev == other.metadata.st_dev && metadata.st_ino == other.metadata.st_ino
        }
    }

    private let url: URL
    private let directory: Int32

    init(_ url: URL, create: Bool = false, checkpoint: HookFilesystemCheckpoint = { _ in }) throws {
        self.url = url
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            var components = Array(url.pathComponents.dropFirst())
            #if canImport(Darwin)
            // Foundation spells these system paths without /private even after symlink resolution.
            if let first = components.first, ["etc", "tmp", "var"].contains(first) {
                components.insert("private", at: 0)
            }
            #endif
            for component in components {
                var next = openat(fd, component, flags)
                var created = false
                if next < 0, errno == ENOENT, create {
                    created = mkdirat(fd, component, 0o777) == 0
                    guard created || errno == EEXIST else { throw Self.posixError() }
                    if created { try checkpoint(.parentCreated) }
                    next = openat(fd, component, flags)
                }
                guard next >= 0 else { throw Self.posixError() }
                let parent = fd
                fd = next
                defer { close(parent) }
                // An existing component can also be the result of an interrupted mkdir.
                if create { try Self.synchronize(parent) }
                if created { try checkpoint(.parentSynced) }
            }
            directory = fd
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(directory) }

    func read(_ name: String) throws -> File? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Self.posixError() }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), metadata.st_uid == geteuid() else {
            throw IntegrationServiceError.conflicts(["\(path(name)) must be a regular file owned by the desktop user."])
        }
        return File(data: try handle.readToEnd() ?? Data(), metadata: metadata)
    }

    func check(_ file: File?, expected: FileFingerprint, name: String) throws {
        guard (file?.fingerprint ?? FileFingerprint(value: "missing")) == expected else { throw stale(name) }
    }

    func hasUsableBackup(_ name: String) throws -> Bool {
        do {
            return try read(name) != nil
        } catch {
            throw backupConflict(name)
        }
    }

    func requireUsableBackup(_ name: String) throws {
        guard try hasUsableBackup(name) else { throw backupConflict(name) }
    }

    func write(_ data: Data, to name: String, preserving file: File?, backup: Bool = false,
               checkpoint: HookFilesystemCheckpoint, beforePublish: () throws -> Void = {}) throws {
        let staged = ".agterm-hooks-\(UUID().uuidString)"
        let fd = openat(directory, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            _ = unlinkat(directory, staged, 0)
        }
        try handle.write(contentsOf: data)
        if let file, fchown(fd, uid_t.max, file.metadata.st_gid) != 0 { throw Self.posixError() }
        guard fchmod(fd, file?.mode ?? 0o600) == 0 else { throw Self.posixError() }
        try Self.synchronize(fd)
        try checkpoint(backup ? .backupStaged : .replacementStaged)
        if !backup { try checkpoint(.beforePublish) }
        try beforePublish()
        try checkLocation()
        if !backup, let file, try read(name)?.matches(file) != true {
            throw stale(name)
        }
        try rename(staged, to: name, mode: backup || file == nil ? .exclusive : .replace)
        try syncPublication(backup: backup, checkpoint: checkpoint)
    }

    func remove(_ name: String, expected: File, backup: (name: String, mustMatch: Bool),
                checkpoint: HookFilesystemCheckpoint,
                beforeVerification: () throws -> Void) throws {
        try checkpoint(.beforeRemovalVerification)
        try beforeVerification()
        try checkLocation()
        guard try read(name)?.matches(expected) == true else { throw stale(name) }
        try checkpoint(.removalVerified)
        if backup.mustMatch {
            try check(try read(backup.name), expected: expected.fingerprint, name: backup.name)
        } else {
            try requireUsableBackup(backup.name)
        }
        let trash = ".agterm-hooks-removed-\(UUID().uuidString)"
        try moveVerified(name, to: trash, expected: expected, checkpoint: checkpoint)
        guard unlinkat(directory, trash, 0) == 0 else { throw Self.posixError() }
        try synchronize()
        try checkpoint(.discarded)
    }

    func moveVerified(_ name: String, to destination: String, expected: File,
                      checkpoint: HookFilesystemCheckpoint) throws {
        try rename(name, to: destination, mode: .exclusive)
        try syncPublication(checkpoint: checkpoint)
        // An editor may have saved between verification and the move. Check the actual item moved.
        guard (try? read(destination)?.matches(expected)) == true else {
            do {
                try rename(destination, to: name, mode: .exclusive)
            } catch {
                throw IntegrationServiceError.conflicts([
                    "\(path(name)) changed during removal. The moved item was kept at \(path(destination))."
                ])
            }
            try synchronize()
            throw stale(name)
        }
    }

    func checkLocation() throws {
        var opened = stat()
        var current = stat()
        guard fstat(directory, &opened) == 0, lstat(url.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw IntegrationServiceError.stalePlan(url.path)
        }
    }

    func syncPublication(backup: Bool = false, checkpoint: HookFilesystemCheckpoint) throws {
        try checkpoint(backup ? .backupPublished : .published)
        try synchronize()
        try checkpoint(backup ? .backupSynced : .publicationSynced)
    }

    func synchronize() throws { try Self.synchronize(directory) }

    static func synchronize(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno != EINTR { throw posixError() }
        }
    }

    func rename(_ source: String, to destination: String, mode: RenameMode) throws {
        if mode == .replace {
            guard renameat(directory, source, directory, destination) == 0 else { throw Self.posixError() }
            return
        }
        #if canImport(Glibc)
        // Swift's Glibc module omits the GNU renameat2 extension.
        typealias RenameAt2 = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
        guard let symbol = dlsym(nil, "renameat2") else { throw POSIXError(.ENOSYS) }
        let renameAt2 = unsafeBitCast(symbol, to: RenameAt2.self)
        let flags: UInt32 = mode == .exchange ? 2 : 1 // RENAME_EXCHANGE or RENAME_NOREPLACE
        let result = source.withCString { from in
            destination.withCString { to in renameAt2(directory, from, directory, to, flags) }
        }
        #else
        let flags = UInt32(mode == .exchange ? RENAME_SWAP : RENAME_EXCL)
        let result = renameatx_np(directory, source, directory, destination, flags)
        #endif
        if result != 0 {
            if errno == EEXIST { throw stale(destination) }
            throw Self.posixError()
        }
    }

    private func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    private func stale(_ name: String) -> IntegrationServiceError { .stalePlan(path(name)) }

    private func backupConflict(_ name: String) -> IntegrationServiceError {
        .conflicts(["\(path(name)) must be a readable regular backup owned by the desktop user."])
    }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
