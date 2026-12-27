/// Constants from `spec/audio-companion-protocol.md` (version 1). That document is normative;
/// if this file and the spec disagree, the spec wins.
/// Port of `core/protocol/.../ProtocolConstants.kt`.
public enum ProtocolConstants {
    public static let protocolVersion: Int = 1

    public static let maxEncodedFrameBytes: Int = 200
    public static let defaultFrameSamples: Int = 320
    public static let defaultSampleRateHz: Int = 16000
    public static let defaultFrameDurationMs: Int = 20
    public static let defaultBitRateBps: Int = 9800
    public static let maxFramesPerDataMsg: Int = 32
    public static let maxReceiverNameBytes: Int = 24
    public static let consentTimeoutSeconds: Int = 60

    public static let receiverIdBytes: Int = 32
    public static let infoSnapshotBytes: Int = 20
    /// Info version 2 appends the watch's last restart (Section 3).
    public static let infoSnapshotV2Bytes: Int = 32

    // GATT identifiers (Section 1). Base UUID is third-party-owned, deliberately not Pebble's.
    public static let baseUUID = "7C2B0000-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    public static let serviceUUID = "7C2B0001-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    public static let infoCharacteristicUUID = "7C2B0002-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    public static let controlCharacteristicUUID = "7C2B0003-9E4D-4FC2-A2B3-1D6E8A1C9F50"
    public static let dataCharacteristicUUID = "7C2B0004-9E4D-4FC2-A2B3-1D6E8A1C9F50"

    // Info characteristic flag bits (Section 3).
    public static let infoFlagReceiverAuthorized: Int = 1 << 0
    public static let infoFlagEnabled: Int = 1 << 1
    public static let infoFlagConsentPending: Int = 1 << 2
    /// bit3: `send_backpressure_events` carries a real count. Firmware that predates the field
    /// leaves those bytes zero, which is indistinguishable from "the transport never refused a
    /// notification" without this bit — so a zero is only meaningful when it is set.
    public static let infoFlagBackpressureCounter: Int = 1 << 3

    // Info characteristic codec bitmap bits (Section 3).
    public static let codecBitmapSpeexWideband: Int = 1 << 0

    // CHECKPOINT receiver_flags bits (Section 4.1).
    public static let receiverFlagLowStorage: UInt32 = 1
    public static let receiverFlagPauseRequested: UInt32 = 2

    // Info watch_capabilities bits (Section 3).
    /// The watch can host Muse's gadget setup service and relay it (Section 4.3).
    public static let capabilityMuseSetup: UInt32 = 1
    /// Push-to-talk: PTT_EVENT/PTT_AUDIO from the watch, ASSISTANT_UPDATE to it (Section 4.4).
    public static let capabilityPushToTalk: UInt32 = 1 << 1
    /// Watch actions an assistant can ask for (Section 4.5).
    public static let capabilityWatchActions: UInt32 = 1 << 2
    /// ASSISTANT_UPDATE AnswerRestart (kind 6) is understood (Section 4.4).
    public static let capabilityAnswerRestart: UInt32 = 1 << 3
    /// A Heard update after Done starts a follow-up on the same screen (Section 4.4).
    public static let capabilityFollowUp: UInt32 = 1 << 4
    /// The watch keeps the conversation: notifications for answers that arrive with its screen
    /// closed, options with the answer, picks, and turns the receiver begins (Section 4.4).
    public static let capabilityConversation: UInt32 = 1 << 5
    public static let capabilityDurableMoments: UInt32 = 1 << 6
    public static let capabilityPhoneFocus: UInt32 = 1 << 7
    /// RECEIVER_OPTIONS is understood, and WATCH_STATS / STREAM_TIME can be sent (Section 4.8).
    public static let capabilityReceiverOptions: UInt32 = 1 << 8
    /// The two-microphone test (Section 4.9), in firmware built for it.
    public static let capabilityDualMicTest: UInt32 = 1 << 9
    /// PRESENCE_REQUEST is understood, and answered with WATCH_PRESENCE (Section 4.10).
    public static let capabilityPresence: UInt32 = 1 << 10
    /// The watch can record its second microphone beside the first (Section 5.1).
    public static let capabilitySecondMic: UInt32 = 1 << 11

    // RECEIVER_OPTIONS, WATCH_STATS and STREAM_TIME sizes (Section 4.8).
    public static let receiverOptionsBytes: Int = 10
    public static let watchStatsV1Bytes: Int = 104
    public static let presenceRequestBytes: Int = 3
    public static let watchPresenceV1Bytes: Int = 18
    public static let streamTimeBytes: Int = 26

    // Two-microphone test (Section 4.9).
    public static let dualMicTestBytes: Int = 16
    public static let dualMicStateBytes: Int = 40
    public static let dualMicAudioHeaderBytes: Int = 11
    public static let dualMicTestMaxSeconds: Int = 48

    // Push-to-talk and watch actions (Sections 4.4, 4.5).
    public static let pttMaxSeconds: Int = 15
    public static let assistantTextMaxBytes: Int = 180
    public static let assistantMaxOptions: Int = 6
    public static let assistantOptionMaxBytes: Int = 48
    public static let watchActionFragmentMaxBytes: Int = 180
    public static let watchActionPayloadMaxBytes: Int = 512
    public static let watchActionFlagMore: UInt8 = 1
    public static let watchActionLabelMaxBytes: Int = 48
    public static let watchActionQuestionMaxBytes: Int = 120
    public static let watchActionOptionMaxBytes: Int = 48
    public static let watchActionMinOptions: Int = 2
    public static let watchActionMaxOptions: Int = 6
    public static let watchActionResultTextMaxBytes: Int = 160
    public static let watchActionAppNameMaxBytes: Int = 48
    public static let watchActionHealthMaxDays: Int = 7
    public static let watchActionFindMaxSeconds: Int = 30
    public static let watchActionNoticeMaxBytes: Int = 120

    // MUSE_SETUP_RX flags (Section 4.3).
    public static let museSetupRxFlagMore: UInt8 = 1

    // STREAM_START flags (Section 5). RESUME marks a re-announcement of an already-running stream
    // to a freshly (re)attached receiver: take the first STREAM_DATA/STREAM_GAP sequence as the
    // contiguity base instead of assuming the stream begins at sequence 0.
    public static let streamStartFlagResume: UInt32 = 1
}

/// One-byte message ids (Sections 4 and 5).
public enum MessageId {
    // Phone -> watch control writes (0x01-0x3F).
    public static let authRequest: Int = 0x01
    public static let authRevoke: Int = 0x02
    public static let checkpoint: Int = 0x03
    public static let pauseRequest: Int = 0x04
    public static let resumeRequest: Int = 0x05
    public static let receiverHealth: Int = 0x06
    public static let enableRequest: Int = 0x07
    public static let phoneMediaState: Int = 0x08
    public static let museSetupOpen: Int = 0x09
    public static let museSetupClose: Int = 0x0A
    public static let museSetupTx: Int = 0x0B
    public static let museSetupDisconnect: Int = 0x0C
    public static let assistantUpdate: Int = 0x0D
    public static let watchAction: Int = 0x0E
    public static let momentSaved: Int = 0x0F
    public static let phoneFocusState: Int = 0x10
    public static let receiverOptions: Int = 0x11
    public static let presenceRequest: Int = 0x13
    public static let dualMicTest: Int = 0x12

    // Watch -> phone control notifications (0x41-0x7F).
    public static let authResult: Int = 0x41
    public static let revoked: Int = 0x42
    public static let ack: Int = 0x43
    public static let stateChanged: Int = 0x44
    public static let error: Int = 0x45
    public static let phoneMediaQuery: Int = 0x46
    public static let museSetupRx: Int = 0x47
    public static let museSetupEvent: Int = 0x48
    public static let pttEvent: Int = 0x49
    public static let watchActionResult: Int = 0x4A
    public static let momentMark: Int = 0x4B
    public static let watchStats: Int = 0x4C
    public static let watchPresence: Int = 0x4E
    public static let dualMicState: Int = 0x4D

    // Watch -> phone data notifications (0x80-0x9F).
    public static let streamStart: Int = 0x80
    public static let streamData: Int = 0x81
    public static let streamGap: Int = 0x82
    public static let streamStop: Int = 0x83
    public static let pttAudio: Int = 0x84
    public static let streamTime: Int = 0x85
    public static let dualMicAudio: Int = 0x86
}
