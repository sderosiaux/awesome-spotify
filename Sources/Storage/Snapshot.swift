import Domain

public struct Snapshot: Sendable {
    public let library: Library
    public let canUndo: Bool
    public let canRedo: Bool
    public let readOnlyReason: String?

    public init(library: Library = Library(), canUndo: Bool = false, canRedo: Bool = false, readOnlyReason: String? = nil) {
        self.library = library
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.readOnlyReason = readOnlyReason
    }
}
