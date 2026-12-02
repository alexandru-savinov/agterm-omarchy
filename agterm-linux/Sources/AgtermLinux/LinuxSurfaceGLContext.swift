enum LinuxSurfaceGLContext {
    static func failure(
        owner: OpaquePointer?, current: OpaquePointer?,
        readVersion: (OpaquePointer) -> (major: Int32, minor: Int32)?
    ) -> String? {
        guard let owner else { return "GtkGLArea has no GL context" }
        guard current == owner else { return "GtkGLArea's GL context is not current" }
        guard let (major, minor) = readVersion(owner) else { return "Unable to query a desktop OpenGL version" }
        guard major > 4 || (major == 4 && minor >= 3) else {
            return "OpenGL 4.3 is required (\(major).\(minor) available)"
        }
        return nil
    }
}
