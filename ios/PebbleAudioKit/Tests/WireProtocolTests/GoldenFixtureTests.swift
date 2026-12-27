import Foundation
import Testing
@testable import WireProtocol

/// Runs every golden fixture in Fixtures/ (copied from spec/fixtures/) against the
/// decoder/encoder. The fixtures are normative (spec Section 9): if this test disagrees with a
/// fixture, the Swift implementation is wrong.
/// Port of `core/protocol/src/jvmTest/.../GoldenFixtureTest.kt`.
@Suite struct GoldenFixtureTest {

    struct FixtureError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private func fixturesDir() throws -> URL {
        guard let resourceURL = Bundle.module.resourceURL else {
            throw FixtureError("Bundle.module has no resourceURL")
        }
        let dir = resourceURL.appendingPathComponent("Fixtures", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw FixtureError("Fixtures directory missing at \(dir.path)")
        }
        return dir
    }

    private func loadFixtures() throws -> [(meta: [String: Any], bin: [UInt8])] {
        let dir = try fixturesDir()
        // speex_* are codec fixtures (real encoded frames), not protocol-message fixtures.
        let jsonFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix("speex_") }
            .sorted()
        try #require(jsonFiles.count >= 44, "expected at least 44 fixtures, found \(jsonFiles.count)")
        return try jsonFiles.map { jsonName in
            let jsonURL = dir.appendingPathComponent(jsonName)
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL))
            guard let meta = object as? [String: Any] else {
                throw FixtureError("\(jsonName): top-level JSON is not an object")
            }
            let binName = String(jsonName.dropLast(".json".count)) + ".bin"
            let bin = try [UInt8](Data(contentsOf: dir.appendingPathComponent(binName)))
            return (meta, bin)
        }
    }

    private func decode(channel: String, bytes: [UInt8]) throws -> DecodeResult {
        switch channel {
        case "info": return AudioCompanionProtocol.decodeInfo(bytes)
        case "control_in": return AudioCompanionProtocol.decodeControlIn(bytes)
        case "control_out": return AudioCompanionProtocol.decodeControlOut(bytes)
        case "data": return AudioCompanionProtocol.decodeData(bytes)
        default: throw FixtureError("unknown fixture channel: \(channel)")
        }
    }

    @Test func allFixturesBehaveAsSpecified() throws {
        var parsed = 0
        var rejected = 0
        var ignored = 0
        for (meta, bin) in try loadFixtures() {
            let name = try str(meta, "name")
            let expect = try str(meta, "expect")
            let channel = try str(meta, "channel")
            let expectedSize = try #require(Int(try str(meta, "size")), "\(name): non-integer size")
            #expect(bin.count == expectedSize, "\(name): .bin size vs json size")
            let result = try decode(channel: channel, bytes: bin)
            switch expect {
            case "parse":
                guard case .decoded(let message) = result else {
                    Issue.record("\(name): expected parse, got \(result)")
                    continue
                }
                verifyReEncode(name, message, bin)
                guard let fields = meta["fields"] as? [String: Any] else {
                    Issue.record("\(name): fixture json has no 'fields' object")
                    continue
                }
                verifyFields(name, message, fields)
                parsed += 1
            case "reject":
                guard case .malformed = result else {
                    Issue.record("\(name): expected reject, got \(result)")
                    continue
                }
                rejected += 1
            case "ignore":
                guard case .unknownMessage = result else {
                    Issue.record("\(name): expected ignore, got \(result)")
                    continue
                }
                ignored += 1
            default:
                throw FixtureError("\(name): unknown expect '\(expect)'")
            }
        }
        // Sanity: the v1 fixture set has all three classes well represented.
        #expect(parsed >= 30, "parsed=\(parsed)")
        #expect(rejected >= 8, "rejected=\(rejected)")
        #expect(ignored == 2, "ignored=\(ignored)")
    }

    private func verifyReEncode(_ name: String, _ message: AudioCompanionMessage, _ bin: [UInt8]) {
        let encoded = message.encode()
        if name.hasSuffix("_v2_appended") {
            // Future-version fixture: our v1 encoder must reproduce the v1 prefix exactly.
            #expect(encoded.count < bin.count, "\(name): v1 encoding should be shorter than appended fixture")
            #expect(
                hex(Array(bin.prefix(encoded.count))) == hex(encoded),
                "\(name): re-encoded v1 prefix mismatch"
            )
        } else {
            #expect(hex(bin) == hex(encoded), "\(name): re-encoded bytes mismatch")
        }
    }

    /// Asserts every field value in the fixture json against the decoded message.
    private func verifyFields(_ name: String, _ message: AudioCompanionMessage, _ fields: [String: Any]) {
        let actual = extractFields(message)
        for (key, expected) in fields {
            guard let actualValue = actual[key] else {
                Issue.record("\(name): decoded \(type(of: message)) has no field '\(key)'")
                continue
            }
            let expectedValue: String
            if let array = expected as? [Any] {
                expectedValue = "[" + array.map { jsonContent($0) }.joined(separator: ", ") + "]"
            } else {
                expectedValue = jsonContent(expected)
            }
            #expect(expectedValue == actualValue, "\(name): field '\(key)'")
        }
    }

    private func extractFields(_ message: AudioCompanionMessage) -> [String: String] {
        switch message {
        case let m as InfoSnapshot:
            return [
                "info_version": String(m.infoVersion),
                "protocol_min": String(m.protocolMin),
                "protocol_max": String(m.protocolMax),
                "service_state": String(m.serviceStateRaw),
                "codec_bitmap": String(m.codecBitmap),
                "flags": String(m.flags),
                "fw_version_packed": String(m.fwVersionPacked),
                // The raw word, because that is what the fixture pins. Whether it MEANS a count
                // is flags bit3, covered by `backpressureCounterIsOnlyACountWhenTheFlagSaysSo`.
                "send_backpressure_events": String(m.sendBackpressureEventsRaw),
            ]
        case let m as AuthRequest:
            return [
                "proto_version": String(m.protoVersion),
                "request_token": String(m.requestToken),
                "receiver_id_hex": hex(m.receiverId),
                "name": m.name,
                "name_len": String(m.name.utf8.count),
            ]
        case let m as AuthRevoke:
            return [
                "request_token": String(m.requestToken),
                "receiver_id_hex": hex(m.receiverId),
            ]
        case let m as Checkpoint:
            return [
                "request_token": String(m.requestToken),
                "stream_id": String(m.streamId),
                "highest_contiguous_sequence_persisted": String(m.highestContiguousSequencePersisted),
                "persisted_sample_index": String(m.persistedSampleIndex),
                "receiver_flags": String(m.receiverFlags),
                "free_storage_hint_kb": String(m.freeStorageHintKb),
            ]
        case let m as PauseRequest:
            return [
                "request_token": String(m.requestToken),
                "reason": String(m.reasonRaw),
            ]
        case let m as ResumeRequest:
            return [
                "request_token": String(m.requestToken),
            ]
        case let m as EnableRequest:
            return [
                "request_token": String(m.requestToken),
            ]
        case let m as PhoneFocusState:
            return ["request_token": String(m.requestToken), "enabled": m.enabled ? "1" : "0"]
        case let m as PhoneMediaState:
            return [
                "request_token": String(m.requestToken),
                "flags": String(m.flags),
            ]
        case is PhoneMediaQuery:
            return [:]
        case let m as ReceiverHealth:
            return [
                "request_token": String(m.requestToken),
                "battery_pct": String(m.batteryPct),
                "app_state": String(m.appStateRaw),
                "queue_depth_frames": String(m.queueDepthFrames),
            ]
        case let m as AssistantUpdate:
            return [
                "request_token": String(m.requestToken),
                "turn": String(m.turn),
                "kind": String(m.kindRaw),
                "detail": String(m.detail),
                "text_hex": hex(m.text),
            ]
        case let m as WatchAction:
            return [
                "request_token": String(m.requestToken),
                "action_id": String(m.actionId),
                "flags": String(m.flags),
                "payload_hex": hex(m.payload),
            ]
        case let m as PttEvent:
            return [
                "turn": String(m.turn),
                "event": String(m.eventRaw),
                "detail": String(m.detail),
                "frame_count": String(m.frameCount),
                "max_seconds": String(m.maxSeconds),
            ]
        case let m as MomentSaved:
            return ["request_token": String(m.requestToken), "mark_id": String(m.markId), "wall_ms": String(m.wallMs)]
        case let m as MomentMark:
            return [
                "mark_id": String(m.markId),
                "flags": String(m.flags),
                "stream_id": String(m.streamId),
                "sample_index": String(m.sampleIndex),
                "wall_ms": String(m.wallMs),
            ]
        case let m as ReceiverOptions:
            return [
                "request_token": String(m.requestToken),
                "features": String(m.features),
                "max_hold_seconds": String(m.maxHoldSeconds),
            ]
        case let m as PresenceRequest:
            return ["request_token": String(m.requestToken), "mode": String(m.modeRaw)]
        case let m as WatchPresence:
            return [
                "presence_version": "1",
                "reason": String(m.reasonRaw),
                "flags": String(m.flags),
                "hw_platform": String(m.hwPlatform),
                "battery_percent": String(m.batteryPercent),
                "seconds_since_motion": String(m.motionAge),
                "seconds_since_button": String(m.buttonAge),
                "seconds_since_power_change": String(m.powerChangeAge),
            ]
        case let m as WatchStats:
            var fields = ["stats_version": String(m.statsVersion)]
            if let v = m.v1 {
                let counters: [String: UInt32] = [
                    "uptime_s": v.uptimeS,
                    "kernel_heap_free_bytes": v.kernelHeapFreeBytes,
                    "spool_capacity_bytes": v.spoolCapacityBytes,
                    "spool_bytes": v.spoolBytes,
                    "spool_high_water_bytes": v.spoolHighWaterBytes,
                    "spool_frames_queued": v.spoolFramesQueued,
                    "spool_frames_unsent": v.spoolFramesUnsent,
                    "spool_dropped_frames": v.spoolDroppedFrames,
                    "spool_check_failures": v.spoolCheckFailures,
                    "captured_frames": v.capturedFrames,
                    "sent_frames": v.sentFrames,
                    "suppressed_silence_frames": v.suppressedSilenceFrames,
                    "send_backpressure_events": v.sendBackpressureEvents,
                    "mic_on_seconds": v.micOnSeconds,
                    "mic_queue_dropped_ms": v.micQueueDroppedMs,
                    "mic_overruns": v.micOverruns,
                    "receiver_gone_count": v.receiverGoneCount,
                    "bursts": v.bursts,
                    "longest_burst_ms": v.longestBurstMs,
                    "longest_hold_s": v.longestHoldS,
                    "memory_trial_sessions": v.memoryTrialSessions,
                    "memory_trial_written_kib": v.memoryTrialWrittenKib,
                    "memory_trial_verified_kib": v.memoryTrialVerifiedKib,
                    "memory_trial_bad_words": v.memoryTrialBadWords,
                ]
                for (key, value) in counters { fields[key] = String(value) }
                fields["flags"] = String(v.flags)
                fields["battery_percent"] = String(v.batteryPercent)
                fields["reason"] = String(v.reasonRaw)
            }
            return fields
        case let m as DualMicTest:
            return [
                "request_token": String(m.requestToken),
                "operation": String(m.operationRaw),
                "seconds": String(m.seconds),
                "clip_id": String(m.clipId),
                "offset": String(m.offset),
                "length": String(m.length),
            ]
        case let m as DualMicState:
            return [
                "phase": String(m.phaseRaw),
                "detail": String(m.detail),
                "channels": String(m.channels),
                "clip_id": String(m.clipId),
                "sample_rate_hz": String(m.sampleRateHz),
                "total_bytes": String(m.totalBytes),
                "crc32": String(m.crc32),
                "dropped_ms": String(m.droppedMs),
                "overruns": String(m.overruns),
                "gain_mdb": String(m.gainMdb),
                "start_wall_ms": String(m.startWallMs),
            ]
        case let m as DualMicAudio:
            return [
                "clip_id": String(m.clipId),
                "offset": String(m.offset),
                "length": String(m.data.count),
            ]
        case let m as StreamTime:
            return [
                "stream_id": String(m.streamId),
                "sequence": String(m.sequence),
                "sample_index": String(m.sampleIndex),
                "wall_ms": String(m.wallMs),
                "flags": String(m.flags),
            ]
        case let m as WatchActionResult:
            var fields = [
                "action_id": String(m.actionId),
                "status": String(m.statusRaw),
                "value": String(m.value),
            ]
            if let text = m.textString { fields["text"] = text }
            return fields
        case let m as PttAudio:
            return [
                "turn": String(m.turn),
                "first_frame": String(m.firstFrame),
                "frame_count": String(m.frames.count),
                "frame_lengths": "[" + m.frames.map { String($0.count) }.joined(separator: ", ") + "]",
            ]
        case let m as MuseSetupOpen:
            return [
                "request_token": String(m.requestToken),
                "window_secs": String(m.windowSeconds),
                "suffix": m.suffix,
                "flags": String(m.flags),
            ]
        case let m as MuseSetupClose:
            return [
                "request_token": String(m.requestToken),
                "reason": String(m.reasonRaw),
            ]
        case let m as MuseSetupTx:
            return [
                "request_token": String(m.requestToken),
                "length": String(m.data.count),
                "data_hex": hex(m.data),
            ]
        case let m as MuseSetupDisconnect:
            return [
                "request_token": String(m.requestToken),
                "delay_ms": String(m.delayMs),
            ]
        case let m as MuseSetupRx:
            return [
                "seq": String(m.seq),
                "flags": String(m.flags),
                "length": String(m.data.count),
                "data_hex": hex(m.data),
            ]
        case let m as MuseSetupEvent:
            return [
                "event": String(m.eventRaw),
                "detail": String(m.detail),
                "mtu": String(m.mtu),
                "seconds_left": String(m.secondsLeft),
            ]
        case let m as AuthResult:
            return [
                "request_token": String(m.requestToken),
                "status": String(m.statusRaw),
                "granted_proto_version": String(m.grantedProtoVersion),
            ]
        case let m as Revoked:
            return [
                "reason": String(m.reasonRaw),
            ]
        case let m as Ack:
            return [
                "request_token": String(m.requestToken),
                "status": String(m.statusRaw),
            ]
        case let m as StateChanged:
            return [
                "service_state": String(m.serviceStateRaw),
            ]
        case let m as ErrorMessage:
            return [
                "error_code": String(m.errorCodeRaw),
                "detail": String(m.detail),
            ]
        case let m as StreamStart:
            return [
                "protocol_version": String(m.protocolVersion),
                "stream_id": String(m.streamId),
                "codec_id": String(m.codecIdRaw),
                "channels": String(m.channels),
                "frame_samples": String(m.frameSamples),
                "sample_rate_hz": String(m.sampleRateHz),
                "bit_rate_bps": String(m.bitRateBps),
                "frame_duration_ms": String(m.frameDurationMs),
                "start_time_ms": String(m.startTimeMs),
                "start_monotonic_ms": String(m.startMonotonicMs),
                "flags": String(m.flags),
            ]
        case let m as StreamData:
            return [
                "stream_id": String(m.streamId),
                "first_sequence": String(m.firstSequence),
                "first_sample_index": String(m.firstSampleIndex),
                "frame_count": String(m.frameCount),
                "frame_lengths": "[" + m.frames.map { String($0.count) }.joined(separator: ", ") + "]",
                "flags": String(m.flags),
            ]
        case let m as StreamGap:
            return [
                "stream_id": String(m.streamId),
                "first_missing_sequence": String(m.firstMissingSequence),
                "missing_frame_count": String(m.missingFrameCount),
                "first_missing_sample_index": String(m.firstMissingSampleIndex),
                "reason": String(m.reasonRaw),
                "watch_drop_counter": String(m.watchDropCounter),
            ]
        case let m as StreamStop:
            return [
                "stream_id": String(m.streamId),
                "reason": String(m.reasonRaw),
                "final_sequence": String(m.finalSequence),
                "final_sample_index": String(m.finalSampleIndex),
                "counters_crc_or_zero": String(m.countersCrcOrZero),
            ]
        default:
            return [:]
        }
    }

    /// Mirrors kotlinx `jsonPrimitive.content`: the primitive's literal content as a string.
    private func jsonContent(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return "\(value)"
    }

    private func str(_ meta: [String: Any], _ key: String) throws -> String {
        guard let value = meta[key] else { throw FixtureError("fixture json missing '\(key)'") }
        return jsonContent(value)
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
