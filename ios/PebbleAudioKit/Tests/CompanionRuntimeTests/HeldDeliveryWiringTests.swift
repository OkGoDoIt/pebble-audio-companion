@testable import CompanionRuntime
import Foundation
import Receiver
import Testing
import WireProtocol

// Held delivery as the app wires it: the runtime's own foreground and charger state choose the
// hold, and moving between foreground and background tells the watch at once.

@Suite struct HeldDeliveryWiringTests {

    private func options(_ fixture: RuntimeFixture) -> [ReceiverOptions] {
        fixture.link.decodedWrites.compactMap { $0 as? ReceiverOptions }
    }

    private func ackLastOptions(_ fixture: RuntimeFixture) {
        fixture.link.pushControl(
            Ack(requestToken: options(fixture).last?.requestToken ?? -1, statusRaw: 0))
    }

    @Test func theRuntimeHoldsOnlyInTheBackgroundOnBattery() async throws {
        let fixture = try RuntimeFixture()
        fixture.link.infoSnapshot = InfoSnapshot(
            infoVersion: 1,
            protocolMin: 1,
            protocolMax: ProtocolConstants.protocolVersion,
            serviceStateRaw: ServiceState.streaming.rawValue,
            codecBitmap: ProtocolConstants.codecBitmapSpeexWideband,
            flags: ProtocolConstants.infoFlagReceiverAuthorized | ProtocolConstants.infoFlagEnabled,
            watchCapabilities: ProtocolConstants.capabilityReceiverOptions,
            fwVersionPacked: (4 << 24) | (9 << 16) | 2
        )
        // In the background, on battery (the default power snapshot is unplugged).
        fixture.foreground.value = false

        try await fixture.beginStreaming()
        #expect(await waitUntil { self.options(fixture).count == 1 })
        #expect(options(fixture).last?.maxHoldSeconds == DeliveryHold.backgroundOnBatterySeconds)
        ackLastOptions(fixture)

        // On screen: the watch is told at once to send what it holds.
        await fixture.runtime.setForeground(true)
        #expect(await waitUntil { self.options(fixture).count == 2 })
        #expect(options(fixture).last?.maxHoldSeconds == 0)
        ackLastOptions(fixture)

        // Back in the background, but on the charger: still live, so nothing new to say.
        var power = fixture.foreground.devicePower
        power.isPluggedIn = true
        fixture.foreground.devicePower = power
        await fixture.runtime.setForeground(false)
        await fixture.drain()
        #expect(options(fixture).count == 2)

        // Off the charger: the next refresh (in the app, the session's keepalive tick; here,
        // called directly, since this fixture's clock does not tick by itself) asks again.
        power.isPluggedIn = false
        fixture.foreground.devicePower = power
        let receiver = fixture.receiver
        let refresh = Task { await receiver.refreshDeliveryHold() }
        #expect(await waitUntil { self.options(fixture).count == 3 })
        #expect(options(fixture).last?.maxHoldSeconds == DeliveryHold.backgroundOnBatterySeconds)
        ackLastOptions(fixture)
        await refresh.value
    }
}
