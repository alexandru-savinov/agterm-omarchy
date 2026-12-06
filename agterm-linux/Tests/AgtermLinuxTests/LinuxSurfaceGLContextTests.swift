import Testing
@testable import AgtermLinux

struct LinuxSurfaceGLContextTests {
    private let owner = OpaquePointer(bitPattern: 1)!

    @Test func skipsVersionReadWithoutItsOwnCurrentContext() {
        let other = OpaquePointer(bitPattern: 2)!
        let contexts: [(OpaquePointer?, OpaquePointer?)] = [(nil, nil), (nil, other), (owner, nil), (owner, other)]
        for (area, current) in contexts {
            var versionReads = 0
            let failure = LinuxSurfaceGLContext.failure(owner: area, current: current) { _ in
                versionReads += 1
                return (4, 6)
            }
            #expect(failure != nil)
            #expect(versionReads == 0)
        }
    }

    @Test func rejectsUnavailableAndOldVersions() {
        let unavailable = LinuxSurfaceGLContext.failure(owner: owner, current: owner) { _ in nil }
        #expect(unavailable != nil)

        let old = LinuxSurfaceGLContext.failure(owner: owner, current: owner) { _ in (4, 2) }
        #expect(old == "OpenGL 4.3 is required (4.2 available)")

        let olderMajor = LinuxSurfaceGLContext.failure(owner: owner, current: owner) { _ in (3, 3) }
        #expect(olderMajor != nil)
    }

    @Test func acceptsTheMinimumAndLaterVersions() {
        for version: (Int32, Int32) in [(4, 3), (4, 6), (5, 0)] {
            var versionReads = 0
            let failure = LinuxSurfaceGLContext.failure(owner: owner, current: owner) { context in
                #expect(context == owner)
                versionReads += 1
                return version
            }
            #expect(failure == nil)
            #expect(versionReads == 1)
        }
    }
}
