package dev.audiocompanion.protocol

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs

class WireTest {
    @Test fun timerLifecycleContract() {
        assertContentEquals(byteArrayOf(11, 1, 0, 0, 0, 0, 60, 0, 0, 0, 1, 3, 84, 101, 97),
            WatchTimers(1, seconds = 60, label = "Tea").payload())
        assertContentEquals(byteArrayOf(11, 3, 0x78, 0x56, 0x34, 0x12, 0, 0, 0, 0, 0, 0),
            WatchTimers(3, id = 0x12345678u).payload())
        assertFailsWith<IllegalArgumentException> { WatchTimers(3).payload() }
        assertFailsWith<IllegalArgumentException> { WatchTimers(5, id = 42u).payload() }
        assertFailsWith<IllegalArgumentException> { WatchTimers(1, seconds = 86401).payload() }
    }

    @Test
    fun smartAlarmWireContract() {
        assertContentEquals(byteArrayOf(10, 1, 0, 11, 18, 1, 1),
            WatchAlarms(1, hour = 11, minute = 18, smart = 1, enabled = 1).payload())
        assertContentEquals(byteArrayOf(10, 2, 3, -1, 30, -1, -1),
            WatchAlarms(2, id = 3, minute = 30).payload())
        kotlin.test.assertFailsWith<IllegalArgumentException> {
            WatchAlarms(1, hour = 24, minute = 18, smart = 1, enabled = 1).payload()
        }
    }


    @Test
    fun longerVersionOneWatchStatsAreAccepted() {
        val v1 = WatchStats.V1(flags = 0x11, uptimeS = 3600u, capturedFrames = 180_000u, batteryPercent = 64, reasonRaw = 4)
        val bytes = WatchStats(v1).encode() + byteArrayOf(0xAA.toByte(), 0xBB.toByte())
        val stats = assertIs<WatchStats>(assertIs<DecodeResult.Decoded>(AudioCompanionProtocol.decodeControlOut(bytes)).message)
        assertEquals(1, stats.statsVersion)
        assertEquals(v1, stats.v1)
        assertContentEquals(bytes.copyOf(ProtocolConstants.WATCH_STATS_V1_BYTES), stats.encode())
    }

    @Test
    fun unknownWatchStatsVersionIsKeptRaw() {
        val bytes = byteArrayOf(MessageId.WATCH_STATS.toByte(), 2, 1, 2, 3)
        val stats = assertIs<WatchStats>(assertIs<DecodeResult.Decoded>(AudioCompanionProtocol.decodeControlOut(bytes)).message)
        assertEquals(2, stats.statsVersion)
        assertEquals(null, stats.v1)
        assertContentEquals(bytes, stats.raw)
        assertContentEquals(bytes, stats.encode())
        assertIs<DecodeResult.Malformed>(AudioCompanionProtocol.decodeControlOut(byteArrayOf(MessageId.WATCH_STATS.toByte())))
    }

    @Test
    fun presenceSaysWhatIsNotKnown() {
        val new = WatchPresence(reasonRaw = 0, flags = WatchPresence.FLAG_IN_MOTION, hwPlatform = 21, batteryPercent = 80)
        assertEquals(null, new.inMotion)
        assertEquals(null, new.secondsSinceMotion)
        assertEquals(null, new.secondsSinceButton)
        assertEquals(null, new.secondsSincePowerChange)
        val bytes = new.encode() + byteArrayOf(1, 2)
        assertEquals(new, assertIs<DecodeResult.Decoded>(AudioCompanionProtocol.decodeControlOut(bytes)).message)
        // Another version may mean anything, so nothing is read from it.
        assertIs<DecodeResult.UnknownMessage>(AudioCompanionProtocol.decodeControlOut(new.encode().also { it[1] = 2 }))
    }

    @Test
    fun u64LittleEndianByteOrder() {
        val bytes = WireWriter().u64(0x0123456789ABCDEFuL).toByteArray()
        assertContentEquals(
            byteArrayOf(0xEF.toByte(), 0xCD.toByte(), 0xAB.toByte(), 0x89.toByte(),
                0x67, 0x45, 0x23, 0x01),
            bytes,
        )
        assertEquals(0x0123456789ABCDEFuL, WireReader(bytes).u64())
    }

    @Test
    fun u64BoundaryValuesRoundTrip() {
        for (value in listOf(
            0uL,
            1uL,
            0xFFuL,
            0x100uL,
            0xFFFFFFFFuL,            // u32 max boundary
            0x100000000uL,           // first value needing the high dword
            0x7FFFFFFFFFFFFFFFuL,    // Long.MAX_VALUE boundary
            0x8000000000000000uL,    // sign-bit boundary
            ULong.MAX_VALUE,
        )) {
            val bytes = WireWriter().u64(value).toByteArray()
            assertEquals(8, bytes.size)
            assertEquals(value, WireReader(bytes).u64(), "round-trip of $value")
        }
    }

    @Test
    fun u64AllOnesIsEightFFBytes() {
        assertContentEquals(
            ByteArray(8) { 0xFF.toByte() },
            WireWriter().u64(ULong.MAX_VALUE).toByteArray(),
        )
    }

    @Test
    fun u32LittleEndianByteOrder() {
        val bytes = WireWriter().u32(0xA1B2C3D4u).toByteArray()
        assertContentEquals(
            byteArrayOf(0xD4.toByte(), 0xC3.toByte(), 0xB2.toByte(), 0xA1.toByte()),
            bytes,
        )
        assertEquals(0xA1B2C3D4u, WireReader(bytes).u32())
        assertEquals(0xFFFFFFFFu, WireReader(WireWriter().u32(0xFFFFFFFFu).toByteArray()).u32())
    }

    @Test
    fun u16LittleEndianByteOrder() {
        val bytes = WireWriter().u16(0xBEEF).toByteArray()
        assertContentEquals(byteArrayOf(0xEF.toByte(), 0xBE.toByte()), bytes)
        assertEquals(0xBEEF, WireReader(bytes).u16())
    }

    @Test
    fun checkpointBoundaryEncodesAllOnes() {
        val cp = Checkpoint(
            requestToken = 0xFF,
            streamId = 0xFFFFFFFFu,
            highestContiguousSequencePersisted = 0xFFFFFFFFu,
            persistedSampleIndex = ULong.MAX_VALUE,
            receiverFlags = 0x3u,
            freeStorageHintKb = 0u,
        )
        val bytes = cp.encode()
        assertEquals(26, bytes.size)
        // persisted_sample_index occupies offsets 10..17 and must be all 0xFF.
        for (i in 10 until 18) {
            assertEquals(0xFF.toByte(), bytes[i], "byte $i")
        }
        val decoded = AudioCompanionProtocol.decodeControlIn(bytes)
        assertIs<DecodeResult.Decoded>(decoded)
        assertEquals(cp, decoded.message)
    }
}
