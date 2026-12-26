import Foundation

/// Minutes of the day a person deleted, and the watch whose recording they were deleted from.
///
/// That recording is destroyed by the delete itself. This is about every OTHER watch: a copy of
/// the same minutes may be on disk already, may still be recording, or may arrive days later from
/// a watch that was out of reach. Whenever it comes, those minutes of it are shown nowhere
/// (`SourceOverlap`) and their audio is removed.
public struct DeletedMinutes: Equatable, Hashable, Sendable {
    public var id: Int64?
    public var watchId: String
    public var startMs: Int64
    public var endMs: Int64

    public init(id: Int64? = nil, watchId: String, startMs: Int64, endMs: Int64) {
        self.id = id
        self.watchId = watchId
        self.startMs = startMs
        self.endMs = endMs
    }
}
