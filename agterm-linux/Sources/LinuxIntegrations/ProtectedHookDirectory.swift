import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Keeps protected writes anchored to one open directory across validation and publication.
final class ProtectedHookDirectory {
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

    init(_ url: URL, create: Bool = false) throws {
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
                if next < 0, errno == ENOENT, create {
                    guard mkdirat(fd, component, 0o777) == 0 || errno == EEXIST else { throw Self.posixError() }
                    next = openat(fd, component, flags)
                }
                guard next >= 0 else { throw Self.posixError() }
                close(fd)
                fd = next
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
            throw IntegrationServiceError.conflicts(["\(path(name)) must be a regular hook file owned by the desktop user."])
        }
        return File(data: try handle.readToEnd() ?? Data(), metadata: metadata)
    }

    func check(_ file: File?, expected: FileFingerprint, name: String) throws {
        guard (file?.fingerprint ?? FileFingerprint(value: "missing")) == expected else { throw stale(name) }
    }

    func write(_ data: Data, to name: String, preserving file: File?, replacing original: File? = nil,
               beforePublish: () throws -> Void = {}) throws {
        let staged = ".agterm-hooks-\(UUID().uuidString)"
        let fd = openat(directory, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var preserve = false
        defer {
            try? handle.close()
            if !preserve { _ = unlinkat(directory, staged, 0) }
        }
        try handle.write(contentsOf: data)
        if let file, fchown(fd, uid_t.max, file.metadata.st_gid) != 0 { throw Self.posixError() }
        guard fchmod(fd, file?.mode ?? 0o600) == 0 else { throw Self.posixError() }
        try handle.synchronize()
        try beforePublish()
        try checkLocation()
        guard let original else {
            try link(staged, to: name)
            return
        }
        guard let incoming = try read(staged) else { throw stale(staged) }
        try exchange(staged, name)
        do {
            guard try read(staged)?.matches(original) == true else { throw stale(name) }
        } catch {
            preserve = true
            do {
                guard try read(name)?.sameInode(as: incoming) == true else { throw stale(name) }
                try exchange(staged, name)
                guard try read(staged)?.matches(incoming) == true else { throw stale(staged) }
                preserve = false
            } catch let restoreError {
                throw recovery(name, staged, detail: restoreError.localizedDescription)
            }
            throw error
        }
    }

    func remove(_ name: String, expected: File, beforeMove: () throws -> Void) throws {
        let displaced = ".agterm-hooks-\(UUID().uuidString)"
        try checkLocation()
        try beforeMove()
        guard renameat(directory, name, directory, displaced) == 0 else { throw Self.posixError() }
        do {
            guard try read(displaced)?.matches(expected) == true else { throw stale(name) }
        } catch {
            do {
                try link(displaced, to: name)
            } catch let restoreError {
                throw recovery(name, displaced, detail: restoreError.localizedDescription)
            }
            guard unlinkat(directory, displaced, 0) == 0 else { throw Self.posixError() }
            throw error
        }
        guard unlinkat(directory, displaced, 0) == 0 else { throw Self.posixError() }
    }

    private func checkLocation() throws {
        var opened = stat()
        var current = stat()
        guard fstat(directory, &opened) == 0, lstat(url.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw IntegrationServiceError.stalePlan(url.path)
        }
    }

    private func link(_ source: String, to destination: String) throws {
        guard linkat(directory, source, directory, destination, 0) == 0 else { throw Self.posixError() }
    }

    private func exchange(_ source: String, _ destination: String) throws {
        #if canImport(Glibc)
        // glibc exposes the atomic Linux exchange, but Swift's Glibc module omits GNU extensions.
        typealias RenameAt2 = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
        guard let symbol = dlsym(nil, "renameat2") else { throw POSIXError(.ENOSYS) }
        let renameAt2 = unsafeBitCast(symbol, to: RenameAt2.self)
        let renameExchange: UInt32 = 2
        let result = source.withCString { from in
            destination.withCString { to in renameAt2(directory, from, directory, to, renameExchange) }
        }
        #else
        let result = renameatx_np(directory, source, directory, destination, UInt32(RENAME_SWAP))
        #endif
        guard result == 0 else { throw Self.posixError() }
    }

    private func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    private func stale(_ name: String) -> IntegrationServiceError { .stalePlan(path(name)) }

    private func recovery(_ name: String, _ saved: String, detail: String) -> IntegrationServiceError {
        .rollbackFailed(destination: path(name), backup: path(saved), detail: detail)
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
