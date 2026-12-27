import CompanionRuntime
import Foundation
import Receiver

// Diagnostics · Two-microphone test. One person making a set of recordings: what to do now, in as
// few words as it takes, and the words to read.
extension Copy {
    enum MicTest {
        static let title = "Two-microphone test"

        // The condition
        static let condition = "Condition"
        static func name(_ condition: DualMicCondition) -> String {
            switch condition {
            case .quietRoom: "Quiet room"
            case .noisyRoom: "Noisy room"
            case .walking: "Walking"
            case .acrossRoom: "Across the room"
            case .conversation: "Conversation"
            case .speakerPlayback: "Speaker playback"
            case .findMicrophones: "Find the microphones"
            }
        }
        static func clips(_ count: Int) -> String {
            count == 1 ? "1 clip" : "\(count) clips"
        }
        static let keepRecording = "Keep recording"

        // Ready
        static func headline(_ condition: DualMicCondition) -> String {
            switch condition {
            case .quietRoom, .noisyRoom, .walking, .acrossRoom: "Read this aloud"
            case .conversation: "Talk as you usually do"
            case .speakerPlayback: "Play something near your watch"
            case .findMicrophones: "Tap your watch’s edges"
            }
        }
        static func line(_ condition: DualMicCondition, keepRecording: Bool) -> String? {
            switch condition {
            case .quietRoom: "Wear your watch as usual, somewhere quiet."
            case .noisyRoom: "Have a fan, music, or other people in the background."
            case .walking: "Keep walking while you read."
            case .acrossRoom: "Leave your watch on the other side of the room."
            case .conversation: "Regular recording pauses while a clip records."
            case .speakerPlayback:
                keepRecording
                    ? "Records one clip after another until you stop."
                    : "Start the sound first, then press Record."
            case .findMicrophones: nil
            }
        }
        /// Where the round watch has its microphones is what this finds out, so it goes all the way
        /// around.
        static func edges(_ shape: WatchShape) -> String {
            switch shape {
            case .rectangular:
                "Tap the upper left edge of your watch five times. Wait a moment. Then tap the "
                    + "lower right edge five times."
            case .round:
                "Tap the edge of your watch at 12 o’clock five times. Wait a moment. Then do the "
                    + "same at 3, 6, and 9 o’clock."
            }
        }
        static func passage(_ number: Int, of total: Int) -> String { "\(number) of \(total)" }
        static let record = "Record"
        static let connect = "Connect your watch to record."
        static let needsFirmware = "Your watch needs the test firmware."

        // Under way
        static let starting = "Starting…"
        static let recording = "Recording"
        static func timeLeft(_ seconds: Int) -> String { "\(seconds) sec left" }
        static let done = "Done"
        static let stop = "Stop"
        static let copying = "Copying from your watch"
        static func percent(_ value: Int) -> String { "\(value)%" }
        static let waiting = "Waiting for your watch. Keep it close."
        static let stopping = "Stops after this clip."
        static let cancel = "Cancel"

        // Over
        static let saved = "Saved"
        static let savedNext = "Saved. Here’s the next one."
        static let readAgain = "Delete the clip to read its passage again."
        static let allRead = "You’ve read them all"
        static let tryAgain = "Try Again"
        static func failure(_ failure: DualMicTestRecorder.Failure) -> (title: String, line: String) {
            switch failure {
            case .notConnected:
                ("Couldn’t reach your watch", "Keep it close and try again.")
            case .refused:
                ("Your watch can’t record right now", "Check its battery and Background Audio.")
            case .microphoneFailed:
                ("The microphones didn’t start", "Wait a moment and try again.")
            case .noMemory:
                ("Your watch is out of memory", "Restart it and try again.")
            case .clipGone:
                ("The recording is gone", "Your watch no longer has it.")
            case .gaveUp:
                ("Couldn’t copy the recording", "Your watch was away for too long.")
            case .couldNotSave:
                ("Couldn’t save the recording", "Free up space on this iPhone and try again.")
            }
        }

        // Saved clips. The two warnings are also the card's heading right after such a clip.
        static let savedClips = "Saved clips"
        static func clipDetail(_ clip: DualMicClip) -> String {
            var parts = [
                clip.recordedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()),
                "\(Int(clip.seconds.rounded())) sec",
            ]
            if let number = DualMicPassage.all.firstIndex(where: { $0.id == clip.info.passageId }) {
                parts.append("Passage \(number + 1)")
            }
            return parts.joined(separator: " · ")
        }
        static let lostAudio = "Some audio was lost"
        static let failedCheck = "Didn’t copy correctly"
        static let share = "Share"
        static let shareAll = "Share All"
        static let delete = "Delete"
        static let deleteAll = "Delete All…"
        static let deleteAllTitle = "Delete all clips?"
        static func deleteAllConfirm(_ count: Int) -> String { "Delete \(clips(count))" }
        static func clipActions(_ clip: DualMicClip) -> String {
            "Actions for \(clip.condition.map(name) ?? title), \(clipDetail(clip))"
        }
    }
}
