import Foundation
import Testing

@testable import Transcription

// The upload transport's two routes. On battery, iOS held background-session uploads that were
// started from the background until the phone was next plugged in (2 to 3 hours, 11-28..12-01),
// so a segment now goes out at once on an in-process session unless the phone is in Low Power
// Mode or hot. These pin when it waits, and that a transfer that never got an answer falls back to
// the slow route with the same body instead of becoming a failure.

@Suite struct UploadRouteTests {
    @Test func wifiOnlyHandsOffToTheSystemWhenWiFiIsUnavailable() {
        let uploader = URLSessionBackgroundUploader(
            sessionIdentifier: "test.\(UUID().uuidString)", immediateRefusal: { nil })
        uploader.setNetworkPolicy({ .wifiOnly }, wifiAvailable: { false })
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        request.allowsCellularAccess = false
        #expect(uploader.refusalForImmediateUpload(request) == .waitingForWiFi)
        request.allowsCellularAccess = true
        #expect(uploader.refusalForImmediateUpload(request) == nil)
    }

    @Test func anOrdinaryPhoneSendsNow() {
        #expect(URLSessionBackgroundUploader.deviceRefusal(lowPowerMode: false, thermal: .nominal) == nil)
        #expect(URLSessionBackgroundUploader.deviceRefusal(lowPowerMode: false, thermal: .fair) == nil)
    }

    @Test func lowPowerModeWaitsForIOS() {
        #expect(
            URLSessionBackgroundUploader.deviceRefusal(lowPowerMode: true, thermal: .nominal)
                == .lowPowerMode)
    }

    @Test func aHotPhoneWaitsForIOS() {
        #expect(URLSessionBackgroundUploader.deviceRefusal(lowPowerMode: false, thermal: .serious) == .hot)
        #expect(URLSessionBackgroundUploader.deviceRefusal(lowPowerMode: false, thermal: .critical) == .hot)
    }

    private static let request = CloudUploadRequest(
        jobId: "seg-1", url: "https://example.invalid/v1/files", headers: [:],
        bodyFilePath: "/tmp/seg-1.body")

    @Test func aTransportFailureOnTheQuickRouteGoesTheSlowWay() {
        let completion = URLSessionBackgroundUploader.completion(
            jobId: "seg-1", immediateRequest: Self.request, httpStatus: nil, body: "",
            transportError: "The Internet connection appears to be offline.", bodyStillThere: true)
        #expect(
            completion
                == .retryInBackground(
                    Self.request, reason: "The Internet connection appears to be offline."))
    }

    @Test func aMissingBodyIsAFailureNotASecondAttempt() {
        let completion = URLSessionBackgroundUploader.completion(
            jobId: "seg-1", immediateRequest: Self.request, httpStatus: nil, body: "",
            transportError: "file gone", bodyStillThere: false)
        #expect(completion == .outcome(CloudUploadOutcome(jobId: "seg-1", httpStatus: 0, error: "file gone")))
    }

    /// The slow route has no slower route behind it: its failure is the coordinator's to see.
    @Test func aTransportFailureOnTheSlowRouteIsAnOutcome() {
        let completion = URLSessionBackgroundUploader.completion(
            jobId: "seg-1", immediateRequest: nil, httpStatus: nil, body: "",
            transportError: "timed out", bodyStillThere: true)
        #expect(completion == .outcome(CloudUploadOutcome(jobId: "seg-1", httpStatus: 0, error: "timed out")))
    }

    /// Any HTTP answer, a refusal included, is the provider speaking; never retried silently.
    @Test func anHttpAnswerIsAnOutcomeOnEitherRoute() {
        for immediate in [Self.request, nil] {
            let completion = URLSessionBackgroundUploader.completion(
                jobId: "seg-1", immediateRequest: immediate, httpStatus: 402, body: "{}",
                transportError: nil, bodyStillThere: true)
            #expect(completion == .outcome(CloudUploadOutcome(jobId: "seg-1", httpStatus: 402, responseBody: "{}")))
        }
    }
}
