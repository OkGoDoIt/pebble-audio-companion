package dev.audiocompanion.protocol

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * Runs every golden fixture in spec/fixtures/ against the decoder/encoder.
 * The fixtures are normative (spec Section 9): if this test disagrees with a fixture,
 * the Kotlin implementation is wrong.
 */
class GoldenFixtureTest {

    private val fixturesDir: File = findFixturesDir()

    private fun findFixturesDir(): File {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            val candidate = File(dir, "spec/fixtures")
            if (candidate.isDirectory) return candidate
            dir = dir.parentFile
        }
        fail("Could not locate spec/fixtures above ${System.getProperty("user.dir")}")
    }

    private fun loadFixtures(): List<Pair<JsonObject, ByteArray>> {
        // speex_* are codec fixtures (real encoded frames), not protocol-message fixtures.
        val jsonFiles = fixturesDir
            .listFiles { f -> f.extension == "json" && !f.name.startsWith("speex_") }
            ?.sortedBy { it.name }
            ?: fail("No fixtures found in $fixturesDir")
        assertTrue(jsonFiles.size >= 44, "expected at least 44 fixtures, found ${jsonFiles.size}")
        return jsonFiles.map { jsonFile ->
            val meta = Json.parseToJsonElement(jsonFile.readText()).jsonObject
            val bin = File(fixturesDir, jsonFile.nameWithoutExtension + ".bin").readBytes()
            meta to bin
        }
    }

    private fun decode(channel: String, bytes: ByteArray): DecodeResult = when (channel) {
        "info" -> AudioCompanionProtocol.decodeInfo(bytes)
        "control_in" -> AudioCompanionProtocol.decodeControlIn(bytes)
        "control_out" -> AudioCompanionProtocol.decodeControlOut(bytes)
        "data" -> AudioCompanionProtocol.decodeData(bytes)
        else -> fail("unknown fixture channel: $channel")
    }

    @Test
    fun allFixturesBehaveAsSpecified() {
        var parsed = 0
        var rejected = 0
        var ignored = 0
        for ((meta, bin) in loadFixtures()) {
            val name = meta.str("name")
            val expect = meta.str("expect")
            val channel = meta.str("channel")
            assertEquals(bin.size, meta.str("size").toInt(), "$name: .bin size vs json size")
            val result = decode(channel, bin)
            when (expect) {
                "parse" -> {
                    val decoded = assertIs<DecodeResult.Decoded>(
                        result, "$name: expected parse, got $result"
                    )
                    verifyReEncode(name, decoded.message, bin)
                    verifyFields(name, decoded.message, meta["fields"]!!.jsonObject)
                    parsed++
                }
                "reject" -> {
                    assertIs<DecodeResult.Malformed>(result, "$name: expected reject, got $result")
                    rejected++
                }
                "ignore" -> {
                    assertIs<DecodeResult.UnknownMessage>(result, "$name: expected ignore, got $result")
                    ignored++
                }
                else -> fail("$name: unknown expect '$expect'")
            }
        }
        // Sanity: the v1 fixture set has all three classes well represented.
        assertTrue(parsed >= 30, "parsed=$parsed")
        assertTrue(rejected >= 8, "rejected=$rejected")
        assertEquals(2, ignored)
    }

    private fun verifyReEncode(name: String, message: AudioCompanionMessage, bin: ByteArray) {
        val encoded = message.encode()
        if (name.endsWith("_v2_appended")) {
            // Future-version fixture: our v1 encoder must reproduce the v1 prefix exactly.
            assertTrue(encoded.size < bin.size, "$name: v1 encoding should be shorter than appended fixture")
            assertEquals(
                bin.copyOfRange(0, encoded.size).toHex(), encoded.toHex(),
                "$name: re-encoded v1 prefix mismatch"
            )
        } else {
            assertEquals(bin.toHex(), encoded.toHex(), "$name: re-encoded bytes mismatch")
        }
    }

    /** Asserts every field value in the fixture json against the decoded message. */
    private fun verifyFields(name: String, message: AudioCompanionMessage, fields: JsonObject) {
        val actual = extractFields(message)
        for ((key, expected) in fields) {
            val actualValue = actual[key] ?: fail("$name: decoded ${message::class.simpleName} has no field '$key'")
            val expectedValue = when (expected) {
                is JsonArray -> expected.jsonArray.map { it.jsonPrimitive.content }.toString()
                else -> expected.jsonPrimitive.content
            }
            assertEquals(expectedValue, actualValue, "$name: field '$key'")
        }
    }

    private fun extractFields(message: AudioCompanionMessage): Map<String, String> = when (message) {
        is InfoSnapshot -> mapOf(
            "info_version" to message.infoVersion.toString(),
            "protocol_min" to message.protocolMin.toString(),
            "protocol_max" to message.protocolMax.toString(),
            "service_state" to message.serviceStateRaw.toString(),
            "codec_bitmap" to message.codecBitmap.toString(),
            "flags" to message.flags.toString(),
            "fw_version_packed" to message.fwVersionPacked.toString(),
            // The raw word, because that is what the fixture pins. Whether it MEANS a count is
            // flags bit3 (`InfoSnapshot.sendBackpressureEvents`).
            "send_backpressure_events" to message.sendBackpressureEventsRaw.toString(),
        )
        is AuthRequest -> mapOf(
            "proto_version" to message.protoVersion.toString(),
            "request_token" to message.requestToken.toString(),
            "receiver_id_hex" to message.receiverId.toHex(),
            "name" to message.name,
            "name_len" to message.name.encodeToByteArray().size.toString(),
        )
        is AuthRevoke -> mapOf(
            "request_token" to message.requestToken.toString(),
            "receiver_id_hex" to message.receiverId.toHex(),
        )
        is Checkpoint -> mapOf(
            "request_token" to message.requestToken.toString(),
            "stream_id" to message.streamId.toString(),
            "highest_contiguous_sequence_persisted" to message.highestContiguousSequencePersisted.toString(),
            "persisted_sample_index" to message.persistedSampleIndex.toString(),
            "receiver_flags" to message.receiverFlags.toString(),
            "free_storage_hint_kb" to message.freeStorageHintKb.toString(),
        )
        is PauseRequest -> mapOf(
            "request_token" to message.requestToken.toString(),
            "reason" to message.reasonRaw.toString(),
        )
        is ResumeRequest -> mapOf(
            "request_token" to message.requestToken.toString(),
        )
        is EnableRequest -> mapOf(
            "request_token" to message.requestToken.toString(),
        )
        is PhoneFocusState -> mapOf(
            "request_token" to message.requestToken.toString(),
            "enabled" to if (message.enabled) "1" else "0",
        )
        is PhoneMediaState -> mapOf(
            "request_token" to message.requestToken.toString(),
            "flags" to message.flags.toString(),
        )
        is PhoneMediaQuery -> emptyMap()
        is ReceiverHealth -> mapOf(
            "request_token" to message.requestToken.toString(),
            "battery_pct" to message.batteryPct.toString(),
            "app_state" to message.appStateRaw.toString(),
            "queue_depth_frames" to message.queueDepthFrames.toString(),
        )
        is AssistantUpdate -> mapOf(
            "request_token" to message.requestToken.toString(),
            "turn" to message.turn.toString(),
            "kind" to message.kindRaw.toString(),
            "detail" to message.detail.toString(),
            "text_hex" to message.text.toHex(),
        )
        is WatchAction -> mapOf(
            "request_token" to message.requestToken.toString(),
            "action_id" to message.actionId.toString(),
            "flags" to message.flags.toString(),
            "payload_hex" to message.payload.toHex(),
        )
        is PttEvent -> mapOf(
            "turn" to message.turn.toString(),
            "event" to message.eventRaw.toString(),
            "detail" to message.detail.toString(),
            "frame_count" to message.frameCount.toString(),
            "max_seconds" to message.maxSeconds.toString(),
        )
        is MomentSaved -> mapOf(
            "request_token" to message.requestToken.toString(),
            "mark_id" to message.markId.toString(),
            "wall_ms" to message.wallMs.toString(),
        )
        is MomentMark -> mapOf(
            "mark_id" to message.markId.toString(),
            "flags" to message.flags.toString(),
            "stream_id" to message.streamId.toString(),
            "sample_index" to message.sampleIndex.toString(),
            "wall_ms" to message.wallMs.toString(),
        )
        is ReceiverOptions -> mapOf(
            "request_token" to message.requestToken.toString(),
            "features" to message.features.toString(),
            "max_hold_seconds" to message.maxHoldSeconds.toString(),
        )
        is PresenceRequest -> mapOf(
            "request_token" to message.requestToken.toString(),
            "mode" to message.modeRaw.toString(),
        )
        is WatchPresence -> mapOf(
            "presence_version" to "1",
            "reason" to message.reasonRaw.toString(),
            "flags" to message.flags.toString(),
            "hw_platform" to message.hwPlatform.toString(),
            "battery_percent" to message.batteryPercent.toString(),
            "seconds_since_motion" to message.secondsSinceMotionRaw.toString(),
            "seconds_since_button" to message.secondsSinceButtonRaw.toString(),
            "seconds_since_power_change" to message.secondsSincePowerChangeRaw.toString(),
        )
        is WatchStats -> buildMap {
            put("stats_version", message.statsVersion.toString())
            message.v1?.let { v ->
                put("flags", v.flags.toString())
                put("uptime_s", v.uptimeS.toString())
                put("kernel_heap_free_bytes", v.kernelHeapFreeBytes.toString())
                put("spool_capacity_bytes", v.spoolCapacityBytes.toString())
                put("spool_bytes", v.spoolBytes.toString())
                put("spool_high_water_bytes", v.spoolHighWaterBytes.toString())
                put("spool_frames_queued", v.spoolFramesQueued.toString())
                put("spool_frames_unsent", v.spoolFramesUnsent.toString())
                put("spool_dropped_frames", v.spoolDroppedFrames.toString())
                put("spool_check_failures", v.spoolCheckFailures.toString())
                put("captured_frames", v.capturedFrames.toString())
                put("sent_frames", v.sentFrames.toString())
                put("suppressed_silence_frames", v.suppressedSilenceFrames.toString())
                put("send_backpressure_events", v.sendBackpressureEvents.toString())
                put("mic_on_seconds", v.micOnSeconds.toString())
                put("mic_queue_dropped_ms", v.micQueueDroppedMs.toString())
                put("mic_overruns", v.micOverruns.toString())
                put("receiver_gone_count", v.receiverGoneCount.toString())
                put("bursts", v.bursts.toString())
                put("longest_burst_ms", v.longestBurstMs.toString())
                put("longest_hold_s", v.longestHoldS.toString())
                put("memory_trial_sessions", v.memoryTrialSessions.toString())
                put("memory_trial_written_kib", v.memoryTrialWrittenKib.toString())
                put("memory_trial_verified_kib", v.memoryTrialVerifiedKib.toString())
                put("memory_trial_bad_words", v.memoryTrialBadWords.toString())
                put("battery_percent", v.batteryPercent.toString())
                put("reason", v.reasonRaw.toString())
            }
        }
        is DualMicTest -> mapOf(
            "request_token" to message.requestToken.toString(),
            "operation" to message.operation.toString(),
            "seconds" to message.seconds.toString(),
            "clip_id" to message.clipId.toString(),
            "offset" to message.offset.toString(),
            "length" to message.length.toString(),
        )
        is DualMicState -> mapOf(
            "phase" to message.phase.toString(),
            "detail" to message.detail.toString(),
            "channels" to message.channels.toString(),
            "clip_id" to message.clipId.toString(),
            "sample_rate_hz" to message.sampleRateHz.toString(),
            "total_bytes" to message.totalBytes.toString(),
            "crc32" to message.crc32.toString(),
            "dropped_ms" to message.droppedMs.toString(),
            "overruns" to message.overruns.toString(),
            "gain_mdb" to message.gainMdb.toString(),
            "start_wall_ms" to message.startWallMs.toString(),
        )
        is DualMicAudio -> mapOf(
            "clip_id" to message.clipId.toString(),
            "offset" to message.offset.toString(),
            "length" to message.data.size.toString(),
        )
        is StreamTime -> mapOf(
            "stream_id" to message.streamId.toString(),
            "sequence" to message.sequence.toString(),
            "sample_index" to message.sampleIndex.toString(),
            "wall_ms" to message.wallMs.toString(),
            "flags" to message.flags.toString(),
        )
        is WatchActionResult -> buildMap {
            put("action_id", message.actionId.toString())
            put("status", message.statusRaw.toString())
            put("value", message.value.toString())
            message.textString?.let { put("text", it) }
        }
        is PttAudio -> mapOf(
            "turn" to message.turn.toString(),
            "first_frame" to message.firstFrame.toString(),
            "frame_count" to message.frames.size.toString(),
            "frame_lengths" to message.frames.map { it.size.toString() }.toString(),
        )
        is MuseSetupOpen -> mapOf(
            "request_token" to message.requestToken.toString(),
            "window_secs" to message.windowSeconds.toString(),
            "suffix" to message.suffix,
            "flags" to message.flags.toString(),
        )
        is MuseSetupClose -> mapOf(
            "request_token" to message.requestToken.toString(),
            "reason" to message.reasonRaw.toString(),
        )
        is MuseSetupTx -> mapOf(
            "request_token" to message.requestToken.toString(),
            "length" to message.data.size.toString(),
            "data_hex" to message.data.toHex(),
        )
        is MuseSetupDisconnect -> mapOf(
            "request_token" to message.requestToken.toString(),
            "delay_ms" to message.delayMs.toString(),
        )
        is MuseSetupRx -> mapOf(
            "seq" to message.seq.toString(),
            "flags" to message.flags.toString(),
            "length" to message.data.size.toString(),
            "data_hex" to message.data.toHex(),
        )
        is MuseSetupEvent -> mapOf(
            "event" to message.eventRaw.toString(),
            "detail" to message.detail.toString(),
            "mtu" to message.mtu.toString(),
            "seconds_left" to message.secondsLeft.toString(),
        )
        is AuthResult -> mapOf(
            "request_token" to message.requestToken.toString(),
            "status" to message.statusRaw.toString(),
            "granted_proto_version" to message.grantedProtoVersion.toString(),
        )
        is Revoked -> mapOf(
            "reason" to message.reasonRaw.toString(),
        )
        is Ack -> mapOf(
            "request_token" to message.requestToken.toString(),
            "status" to message.statusRaw.toString(),
        )
        is StateChanged -> mapOf(
            "service_state" to message.serviceStateRaw.toString(),
        )
        is ErrorMessage -> mapOf(
            "error_code" to message.errorCodeRaw.toString(),
            "detail" to message.detail.toString(),
        )
        is StreamStart -> mapOf(
            "protocol_version" to message.protocolVersion.toString(),
            "stream_id" to message.streamId.toString(),
            "codec_id" to message.codecIdRaw.toString(),
            "channels" to message.channels.toString(),
            "frame_samples" to message.frameSamples.toString(),
            "sample_rate_hz" to message.sampleRateHz.toString(),
            "bit_rate_bps" to message.bitRateBps.toString(),
            "frame_duration_ms" to message.frameDurationMs.toString(),
            "start_time_ms" to message.startTimeMs.toString(),
            "start_monotonic_ms" to message.startMonotonicMs.toString(),
            "flags" to message.flags.toString(),
        )
        is StreamData -> mapOf(
            "stream_id" to message.streamId.toString(),
            "first_sequence" to message.firstSequence.toString(),
            "first_sample_index" to message.firstSampleIndex.toString(),
            "frame_count" to message.frameCount.toString(),
            "frame_lengths" to message.frames.map { it.size.toString() }.toString(),
            "flags" to message.flags.toString(),
        )
        is StreamGap -> mapOf(
            "stream_id" to message.streamId.toString(),
            "first_missing_sequence" to message.firstMissingSequence.toString(),
            "missing_frame_count" to message.missingFrameCount.toString(),
            "first_missing_sample_index" to message.firstMissingSampleIndex.toString(),
            "reason" to message.reasonRaw.toString(),
            "watch_drop_counter" to message.watchDropCounter.toString(),
        )
        is StreamStop -> mapOf(
            "stream_id" to message.streamId.toString(),
            "reason" to message.reasonRaw.toString(),
            "final_sequence" to message.finalSequence.toString(),
            "final_sample_index" to message.finalSampleIndex.toString(),
            "counters_crc_or_zero" to message.countersCrcOrZero.toString(),
        )
    }

    private fun JsonObject.str(key: String): String = this[key]!!.jsonPrimitive.content

    private fun ByteArray.toHex(): String = joinToString("") { b ->
        (b.toInt() and 0xFF).toString(16).padStart(2, '0')
    }
}
