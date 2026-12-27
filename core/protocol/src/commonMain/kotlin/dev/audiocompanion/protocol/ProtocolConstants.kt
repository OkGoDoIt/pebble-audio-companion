package dev.audiocompanion.protocol

/**
 * Constants from `spec/audio-companion-protocol.md` (version 1). That document is normative;
 * if this file and the spec disagree, the spec wins.
 */
object ProtocolConstants {
    const val PROTOCOL_VERSION: Int = 1

    const val MAX_ENCODED_FRAME_BYTES: Int = 200
    const val DEFAULT_FRAME_SAMPLES: Int = 320
    const val DEFAULT_SAMPLE_RATE_HZ: Int = 16000
    const val DEFAULT_FRAME_DURATION_MS: Int = 20
    const val DEFAULT_BIT_RATE_BPS: Int = 9800
    const val MAX_FRAMES_PER_DATA_MSG: Int = 32
    const val MAX_RECEIVER_NAME_BYTES: Int = 24
    const val CONSENT_TIMEOUT_SECONDS: Int = 60

    const val RECEIVER_ID_BYTES: Int = 32
    const val INFO_SNAPSHOT_BYTES: Int = 20
    /** Info v2 appends the watch's last restart (12 bytes). */
    const val INFO_SNAPSHOT_V2_BYTES: Int = 32

    // GATT identifiers (Section 1). Base UUID is third-party-owned, deliberately not Pebble's.
    const val BASE_UUID: String = "7C2B0000-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    const val SERVICE_UUID: String = "7C2B0001-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    const val INFO_CHARACTERISTIC_UUID: String = "7C2B0002-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    const val CONTROL_CHARACTERISTIC_UUID: String = "7C2B0003-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    const val DATA_CHARACTERISTIC_UUID: String = "7C2B0004-9E4D-4FC2-A2B3-1D6E8A1C9F50"

    // Info characteristic flag bits (Section 3).
    const val INFO_FLAG_RECEIVER_AUTHORIZED: Int = 1 shl 0
    const val INFO_FLAG_ENABLED: Int = 1 shl 1
    const val INFO_FLAG_CONSENT_PENDING: Int = 1 shl 2

    /**
     * bit3: `send_backpressure_events` carries a real count. Firmware that predates the field
     * leaves those bytes zero, which is indistinguishable from "the transport never refused a
     * notification" without this bit — so a zero is only meaningful when it is set.
     */
    const val INFO_FLAG_BACKPRESSURE_COUNTER: Int = 1 shl 3

    // Info characteristic codec bitmap bits (Section 3).
    const val CODEC_BITMAP_SPEEX_WIDEBAND: Int = 1 shl 0

    // CHECKPOINT receiver_flags bits (Section 4.1).
    const val RECEIVER_FLAG_LOW_STORAGE: UInt = 1u
    const val RECEIVER_FLAG_PAUSE_REQUESTED: UInt = 2u

    // STREAM_START flags (Section 5). RESUME marks a re-announcement of an already-running stream
    // to a freshly (re)attached receiver: take the first STREAM_DATA/STREAM_GAP sequence as the
    // contiguity base instead of assuming the stream begins at sequence 0.
    const val STREAM_START_FLAG_RESUME: UInt = 1u

    // Info watch_capabilities bits (Section 3).
    /** The watch can host Muse's gadget setup service and relay it (Section 4.3). */
    const val CAPABILITY_MUSE_SETUP: UInt = 1u
    /** Push-to-talk (Section 4.4). */
    const val CAPABILITY_PUSH_TO_TALK: UInt = 2u
    /** Watch actions an assistant can ask for (Section 4.5). */
    const val CAPABILITY_WATCH_ACTIONS: UInt = 4u
    /** ASSISTANT_UPDATE AnswerRestart (kind 6) is understood (Section 4.4). */
    const val CAPABILITY_ANSWER_RESTART: UInt = 8u
    /** A Heard update after Done starts a follow-up on the same screen (Section 4.4). */
    const val CAPABILITY_FOLLOW_UP: UInt = 16u
    /**
     * The watch keeps the conversation: notifications for answers that arrive with its screen
     * closed, options with the answer, picks, and turns the receiver begins (Section 4.4).
     */
    const val CAPABILITY_CONVERSATION: UInt = 32u
    const val CAPABILITY_DURABLE_MOMENTS: UInt = 64u
    const val CAPABILITY_PHONE_FOCUS: UInt = 128u
    /** RECEIVER_OPTIONS is understood, and WATCH_STATS / STREAM_TIME can be sent (Section 4.8). */
    const val CAPABILITY_RECEIVER_OPTIONS: UInt = 256u
    /** PRESENCE_REQUEST is understood, and answered with WATCH_PRESENCE (Section 4.10). */
    const val CAPABILITY_PRESENCE: UInt = 1024u
    /** The two-microphone test (Section 4.9), in firmware built for it. */
    const val CAPABILITY_DUAL_MIC_TEST: UInt = 512u
    /** The watch can record its second microphone beside the first (Section 5.1). */
    const val CAPABILITY_SECOND_MIC: UInt = 2048u

    // RECEIVER_OPTIONS, WATCH_STATS and STREAM_TIME sizes (Section 4.8).
    const val RECEIVER_OPTIONS_BYTES: Int = 10
    const val WATCH_STATS_V1_BYTES: Int = 104
    const val PRESENCE_REQUEST_BYTES: Int = 3
    const val WATCH_PRESENCE_V1_BYTES: Int = 18
    const val STREAM_TIME_BYTES: Int = 26

    // Two-microphone test sizes (Section 4.9).
    const val DUAL_MIC_TEST_BYTES: Int = 16
    const val DUAL_MIC_STATE_BYTES: Int = 40
    const val DUAL_MIC_AUDIO_HEADER_BYTES: Int = 11

    const val PTT_MAX_SECONDS: Int = 15
    const val ASSISTANT_TEXT_MAX_BYTES: Int = 180
    const val ASSISTANT_MAX_OPTIONS: Int = 6
    const val ASSISTANT_OPTION_MAX_BYTES: Int = 48
    const val WATCH_ACTION_FRAGMENT_MAX_BYTES: Int = 180
    const val WATCH_ACTION_FLAG_MORE: Int = 1

    // Muse gadget setup relay (Section 4.3).
    const val MUSE_SUFFIX_BYTES: Int = 6
    const val MUSE_SETUP_TX_MAX_BYTES: Int = 240
    const val MUSE_SETUP_RX_MAX_BYTES: Int = 249
    const val MUSE_SETUP_RX_FLAG_MORE: Int = 1
}

/** One-byte message ids (Sections 4 and 5). */
object MessageId {
    // Phone -> watch control writes (0x01-0x3F).
    const val AUTH_REQUEST: Int = 0x01
    const val AUTH_REVOKE: Int = 0x02
    const val CHECKPOINT: Int = 0x03
    const val PAUSE_REQUEST: Int = 0x04
    const val RESUME_REQUEST: Int = 0x05
    const val RECEIVER_HEALTH: Int = 0x06
    const val ENABLE_REQUEST: Int = 0x07
    const val PHONE_MEDIA_STATE: Int = 0x08
    const val MUSE_SETUP_OPEN: Int = 0x09
    const val MUSE_SETUP_CLOSE: Int = 0x0A
    const val MUSE_SETUP_TX: Int = 0x0B
    const val MUSE_SETUP_DISCONNECT: Int = 0x0C
    const val ASSISTANT_UPDATE: Int = 0x0D
    const val WATCH_ACTION: Int = 0x0E

    // Watch -> phone control notifications (0x41-0x7F).
    const val AUTH_RESULT: Int = 0x41
    const val REVOKED: Int = 0x42
    const val ACK: Int = 0x43
    const val STATE_CHANGED: Int = 0x44
    const val ERROR: Int = 0x45
    const val PHONE_MEDIA_QUERY: Int = 0x46
    const val MUSE_SETUP_RX: Int = 0x47
    const val MUSE_SETUP_EVENT: Int = 0x48
    const val PTT_EVENT: Int = 0x49
    const val WATCH_ACTION_RESULT: Int = 0x4A
    const val MOMENT_MARK: Int = 0x4B
    const val MOMENT_SAVED: Int = 0x0F
    const val PHONE_FOCUS_STATE: Int = 0x10
    const val RECEIVER_OPTIONS: Int = 0x11
    const val WATCH_STATS: Int = 0x4C
    const val PRESENCE_REQUEST: Int = 0x13
    const val WATCH_PRESENCE: Int = 0x4E
    const val DUAL_MIC_TEST: Int = 0x12
    const val DUAL_MIC_STATE: Int = 0x4D

    // Watch -> phone data notifications (0x80-0x9F).
    const val STREAM_START: Int = 0x80
    const val STREAM_DATA: Int = 0x81
    const val STREAM_GAP: Int = 0x82
    const val STREAM_STOP: Int = 0x83
    const val PTT_AUDIO: Int = 0x84
    const val STREAM_TIME: Int = 0x85
    const val DUAL_MIC_AUDIO: Int = 0x86
}
