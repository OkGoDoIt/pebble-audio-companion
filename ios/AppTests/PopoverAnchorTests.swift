import CoreGraphics
import Foundation
import Testing

// The 2026-12-10 abort: `-[UIPopoverPresentationController presentationTransitionWillBegin]`
// threw because the popover's source view was gone, with no app frame on the stack. UIKit holds
// a popover's anchor weakly, so any popover whose anchor can be rebuilt between the tap and the
// after-commit presentation can do this. The coverage strips' explain line is now drawn in the
// card (`coverageCallout`), and these pin both halves: the callout stays on the strip, and no
// unanchorable presentation comes back.

@Suite("popover anchoring")
struct PopoverAnchorTests {
    // MARK: Callout placement

    @Test func aSpanInTheMiddleCentresTheBubbleAndArrowOnIt() {
        let place = CoverageCalloutPlacement.place(
            span: 0.4...0.6, stripWidth: 300, bubbleWidth: 120)
        #expect(place.bubbleCenterX == 150)
        #expect(place.arrowX == 150)
    }

    @Test func aSpanAtEitherEndKeepsTheBubbleOnTheStrip() {
        let left = CoverageCalloutPlacement.place(
            span: 0.0...0.02, stripWidth: 300, bubbleWidth: 120)
        #expect(left.bubbleCenterX == 60)
        // The arrow follows the span but stays clear of the bubble's rounded corner.
        #expect(left.arrowX == 12)

        let right = CoverageCalloutPlacement.place(
            span: 0.98...1.0, stripWidth: 300, bubbleWidth: 120)
        #expect(right.bubbleCenterX == 240)
        #expect(right.arrowX == 288)
    }

    @Test func aBubbleWiderThanTheStripIsCentredOnIt() {
        let place = CoverageCalloutPlacement.place(
            span: 0.9...1.0, stripWidth: 200, bubbleWidth: 260)
        #expect(place.bubbleCenterX == 100)
        #expect(place.arrowX == 188)
    }

    @Test func anUnmeasuredStripPlacesNothingOffscreen() {
        let place = CoverageCalloutPlacement.place(span: 0.5...0.6, stripWidth: 0, bubbleWidth: 80)
        #expect(place == CoverageCalloutPlacement(bubbleCenterX: 0, arrowX: 0))
    }

    // MARK: No unanchorable presentation in the app

    private static let roots = ["App", "Shared", "Widgets", "FocusFilter"]

    private func sources() throws -> [(path: String, text: String)] {
        let manager = FileManager.default
        var found: [(String, String)] = []
        for root in Self.roots {
            let url = SwiftSource.iosRoot.appending(path: root)
            guard let walker = manager.enumerator(at: url, includingPropertiesForKeys: nil) else {
                continue
            }
            for case let file as URL in walker where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                found.append((file.path(), SwiftSource.sanitize(text)))
            }
        }
        return found
    }

    @Test func theScanSeesTheApp() throws {
        // Guards the guard: an empty tree would pass everything below.
        #expect(try sources().contains { $0.path.hasSuffix("CoverageStrip.swift") })
    }

    /// A SwiftUI `.popover` is a UIKit popover on every size class once it adapts as one, and
    /// on iPad and the large iPhone screen it is one regardless. Its anchor is whatever view it
    /// is attached to, which SwiftUI may replace at any update. Draw the content in place, or
    /// use a sheet.
    @Test func noSwiftUIPopover() throws {
        let offenders = try sources().filter { $0.text.contains(".popover(") }.map(\.path)
        #expect(offenders.isEmpty, "SwiftUI .popover in: \(offenders)")
    }

    /// A share sheet or action sheet built by hand becomes a popover on a regular-width screen
    /// and needs a `sourceView`/`sourceItem` set on it before it is presented.
    @Test func handBuiltActivityAndAlertSheetsAreAnchored() throws {
        let offenders = try sources().filter { source in
            let builds =
                source.text.contains("UIActivityViewController(")
                || source.text.contains("UIAlertController(")
            return builds && !source.text.contains("popoverPresentationController")
        }.map(\.path)
        #expect(offenders.isEmpty, "unanchored UIKit sheet in: \(offenders)")
    }

    /// `UIDocumentInteractionController` menus are popovers from the given view; that view has
    /// to be on screen when they are asked for.
    @Test func documentInteractionMenusCheckTheirAnchor() throws {
        let offenders = try sources().filter { source in
            let presents =
                source.text.contains("presentOpenInMenu(")
                || source.text.contains("presentOptionsMenu(")
            return presents && !source.text.contains("canPresent(from:")
        }.map(\.path)
        #expect(offenders.isEmpty, "menu presented without an on-screen check in: \(offenders)")
    }
}
