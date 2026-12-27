import SegmentStore

/// Where adding a watch stands.
public enum AddingWatch: Equatable, Sendable {
    case notAdding
    /// Looking for watches, with what has turned up so far.
    case looking(WatchesToAdd)
    /// The question is on this watch.
    case asking(WatchesToAdd.Candidate)
    /// It accepted, and is on the list.
    case added(WatchID)
    /// It did not come to that, and why. Nothing is left of the attempt.
    case failed(WatchesToAdd.Candidate, Failure)

    public enum Failure: Equatable, Sendable {
        /// Someone said no on the watch, or let the question lapse there.
        case declined
        /// It belongs to another phone, which has to let it go first.
        case boundToAnotherPhone
        /// It could not be reached, or was lost while it was being asked.
        case lost
        /// It was there but never answered.
        case noAnswer
    }
}
