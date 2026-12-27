import Foundation

// Two watches (docs/two-watches-design.md). Words that already existed stay where they were; these
// are the ones a second watch needed.

extension Copy {
    enum Watches {
        // MARK: Settings

        static let add = "Add a Watch"
        /// The capture switch, once it covers more than one watch.
        static let recordTitle = "Record from your watches"

        // MARK: One word per state

        static let recording = Copy.Status.recording
        static let ready = "Ready"
        static let starting = "Starting…"
        static let switchedOff = "Background audio off"
        static let charging = "Charging"
        static let notConnected = "Not connected"

        static func battery(_ percent: Int) -> String { "\(percent)%" }
        /// When the watch now recording took over today: "Since 2:14 PM".
        static func since(_ time: String) -> String { "Since \(time)" }

        // MARK: A watch's page

        static let recordsWhenWorn = "Records when you put it on."
        static let recordFromThis = "Record from This Watch"
        static let name = "Name"
        static let rename = "Rename Watch"
        static let remove = "Remove This Watch…"
        static func removeTitle(_ name: String) -> String { "Remove \(name)?" }
        static let removeMessage = "It can no longer send audio to this phone. Your recordings are kept."
        /// No ellipsis: this one is the step itself.
        static let removeConfirm = "Remove This Watch"

        // MARK: Adding

        static let connectedToPhone = "Connected to this iPhone"
        static let nearby = "Nearby"
        static let looking = "Looking for watches…"
        static let noneToAdd = "No watch ready to add"
        static let noneToAddLine = "Connect your watch in the Pebble app, and keep it close."
        static let needsFirmware = "Needs the audio firmware"
        static let setUp = "Set Up"
        static func asking(_ name: String) -> String {
            "\(name) is asking to allow this phone to receive audio."
        }
        static func notAdded(_ name: String) -> String { "\(name) was not added." }
        static let lost = "Lost the connection"
        static func lostLine(_ name: String) -> String { "Keep \(name) close to your phone." }
        static func added(_ name: String) -> String { "\(name) is ready" }
        static let addedLine = "The one you wear does the recording."

        // MARK: Setting up one that needs the firmware

        /// Only what the Pebble app and the watch really do: see `Copy.FirmwareInstall`.
        enum SetUp {
            static func title(_ name: String) -> String { "Set up \(name)" }
            static func which(_ name: String) -> String { "Which watch is \(name)?" }
            static func installFor(_ name: String) -> String { "Install for \(name)" }
            /// Above the iOS menu, under "Choose Pebble".
            static let chooseLine = "It installs the firmware for you."

            static let send = "Send the audio firmware"
            static func madeFor(_ name: String) -> String { "Made for \(name)" }
            static func sent(_ version: String, _ name: String) -> String {
                "\(version), made for \(name)"
            }

            static let install = "Let it install"
            static let restarts = "Your watch restarts by itself."
            static let installing = "The Pebble app shows the progress. " + restarts
            static func waiting(_ name: String) -> String { "Waiting for \(name)" }
            static let installed = "Installed."
            static let nothingHappening = "Nothing happening in the Pebble app?"

            /// A new watch asks twice: to turn background audio on, and to allow this phone.
            static let asks = "Your watch asks you first."
            static let allow = "Choose Allow each time your watch asks."
            static let allowed = "Allowed on your watch."
        }

        // MARK: Spoken

        static func spokenBattery(_ percent: Int) -> String { "battery \(percent) percent" }
    }
}
