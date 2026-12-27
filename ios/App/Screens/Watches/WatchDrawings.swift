import Receiver
import SwiftUI

// The two watches, drawn. One color, like the symbols beside them.
//
// The rectangular one follows SF Symbols' `applewatch`, which the app uses for a watch everywhere
// else. The round one is its sibling: the same strap, line weight, and pale screen, with one button
// on the left and three on the right. Both live in the same 186 × 212 box, so one height fits both.

/// A watch at `height`, in the current foreground style.
struct WatchGlyph: View {
    enum Face {
        /// A pale screen, as `applewatch` has.
        case pale
        /// Sound on the screen: the watch recording.
        case sound
    }

    let shape: WatchShape
    let height: CGFloat
    var face: Face = .pale

    var body: some View {
        ZStack {
            WatchOutline(shape: shape, part: .body)
            if shape == .round { WatchOutline(shape: shape, part: .strap) }
            WatchOutline(shape: shape, part: .buttons)
            switch face {
            case .pale: WatchOutline(shape: shape, part: .screen).opacity(0.3)
            case .sound: WatchOutline(shape: shape, part: .sound)
            }
        }
        .frame(width: height * WatchOutline.box.width / WatchOutline.box.height, height: height)
        .accessibilityHidden(true)
    }
}

/// One part of a watch, in the shared box.
struct WatchOutline: Shape {
    enum Part { case body, screen, strap, buttons, sound }

    static let box = CGRect(x: 7, y: 16, width: 186, height: 212)
    private static let center = CGPoint(x: 100, y: 122)

    let shape: WatchShape
    let part: Part

    func path(in rect: CGRect) -> Path {
        let scale = rect.height / Self.box.height
        return drawing.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -Self.box.minX, y: -Self.box.minY))
    }

    private var drawing: Path {
        switch (part, shape) {
        case (.body, .round):
            // The ring, 14 thick on a 75 radius.
            return Path(ellipseIn: Self.circle(68)).strokedPath(StrokeStyle(lineWidth: 14))
        case (.body, .rectangular):
            return Self.rectangularBody.subtracting(Self.rectangularScreen)
        case (.screen, .round): return Path(ellipseIn: Self.circle(61))
        case (.screen, .rectangular): return Self.rectangularScreen
        case (.strap, .round): return Self.roundStraps
        // Part of the body: the strap runs into the case.
        case (.strap, .rectangular): return Path()
        case (.buttons, .round):
            return Self.joined([-34, 0, 34, 180].map { angle in
                Path(
                    roundedRect: CGRect(x: 170, y: 113, width: 15, height: 18), cornerRadius: 4.5
                ).applying(Self.turn(angle))
            })
        case (.buttons, .rectangular):
            return Path(roundedRect: CGRect(x: 160, y: 83, width: 16, height: 32), cornerRadius: 6)
        case (.sound, _):
            return Self.joined([(70, 34), (85, 66), (100, 84), (115, 52), (130, 30)].map { x, height in
                Path(
                    roundedRect: CGRect(x: x - 4.5, y: 122 - height / 2, width: 9, height: height),
                    cornerRadius: 4.5)
            })
        }
    }

    private static func circle(_ radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    private static func turn(_ degrees: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: degrees * .pi / 180)
            .translatedBy(x: -center.x, y: -center.y)
    }

    private static func joined(_ paths: [Path]) -> Path {
        paths.reduce(into: Path()) { $0.addPath($1) }
    }

    /// Both ends of the round watch's strap. Each tucks under the ring.
    private static let roundStraps: Path = {
        func end(_ flip: CGFloat) -> Path {
            func y(_ up: CGFloat) -> CGFloat { center.y - flip * up }
            var path = Path()
            path.move(to: CGPoint(x: 81, y: y(105)))
            path.addLine(to: CGPoint(x: 119, y: y(105)))
            path.addCurve(
                to: CGPoint(x: 129, y: y(97)), control1: CGPoint(x: 124.5, y: y(105)),
                control2: CGPoint(x: 128, y: y(102)))
            path.addLine(to: CGPoint(x: 134, y: y(60)))
            path.addLine(to: CGPoint(x: 66, y: y(60)))
            path.addLine(to: CGPoint(x: 71, y: y(97)))
            path.addCurve(
                to: CGPoint(x: 81, y: y(105)), control1: CGPoint(x: 72, y: y(102)),
                control2: CGPoint(x: 75.5, y: y(105)))
            path.closeSubpath()
            return path.subtracting(Path(ellipseIn: circle(68)))
        }
        return joined([end(1), end(-1)])
    }()

    private static let rectangularScreen = Path(
        roundedRect: CGRect(x: 48, y: 61, width: 104, height: 122), cornerRadius: 24,
        style: .circular)

    /// The case and the strap in one outline, a quarter of it drawn and turned over twice.
    private static let rectangularBody: Path = {
        var path = Path()
        func quarter(_ sx: CGFloat, _ sy: CGFloat, reversed: Bool) {
            func p(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
                CGPoint(x: center.x + sx * dx, y: center.y + sy * dy)
            }
            // From the middle of the side to the end of the strap.
            if !reversed {
                path.addLine(to: p(66, 38))
                path.addCurve(to: p(49, 68), control1: p(66, 51), control2: p(59, 62))
                path.addCurve(to: p(41, 77), control1: p(45, 70), control2: p(42, 73))
                path.addLine(to: p(35, 96))
                path.addCurve(to: p(23, 105), control1: p(33, 102), control2: p(29, 105))
            } else {
                path.addLine(to: p(23, 105))
                path.addCurve(to: p(35, 96), control1: p(29, 105), control2: p(33, 102))
                path.addLine(to: p(41, 77))
                path.addCurve(to: p(49, 68), control1: p(42, 73), control2: p(45, 70))
                path.addCurve(to: p(66, 38), control1: p(59, 62), control2: p(66, 51))
            }
        }
        path.move(to: CGPoint(x: center.x + 66, y: center.y))
        quarter(1, 1, reversed: false)
        quarter(-1, 1, reversed: true)
        quarter(-1, -1, reversed: false)
        quarter(1, -1, reversed: true)
        path.closeSubpath()
        return path
    }()
}

/// A watch on a tile. The watch in use stands on solid tint, with sound on its screen while it
/// records; one that is only being offered stands on the pale tile the app's watch rows have.
struct WatchTile: View {
    let shape: WatchShape
    let side: CGFloat
    var inUse = false
    var face: WatchGlyph.Face = .pale

    var body: some View {
        RoundedRectangle(cornerRadius: side / 4)
            .fill(inUse ? Tokens.tint : Tokens.tintFill12)
            .frame(width: side, height: side)
            .overlay {
                WatchGlyph(shape: shape, height: side * 0.6, face: face)
                    .foregroundStyle(inUse ? Tokens.onTint : Tokens.tint)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - The prompt on a round watch

/// What a round watch shows while it asks: `WatchFaceMock`'s round counterpart, in the same fixed
/// tones. Allow is beside the upper button and Decline beside the lower one, where they are.
struct RoundWatchFaceMock: View {
    /// Across the case.
    var diameter: CGFloat = 244

    /// Everything below is placed on a 206 pt case.
    private var k: CGFloat { diameter / 206 }

    /// The case is near black, so on the dark ground its edge and buttons need to be drawn.
    private static let edge = Color(lightRGBA: (0, 0, 0, 0), darkRGBA: (255, 255, 255, 0.28))
    private static let button = Color(light: 0x1C1C1E, dark: 0x48484A)

    var body: some View {
        ZStack {
            VStack(spacing: 146 * k) {
                UnevenRoundedRectangle(topLeadingRadius: 8 * k, topTrailingRadius: 8 * k)
                    .fill(Tokens.watchStrap)
                    .frame(width: 120 * k, height: 56 * k)
                UnevenRoundedRectangle(bottomLeadingRadius: 8 * k, bottomTrailingRadius: 8 * k)
                    .fill(Tokens.watchStrap)
                    .frame(width: 120 * k, height: 56 * k)
            }
            ForEach([-31, 0, 31, 180], id: \.self) { angle in
                RoundedRectangle(cornerRadius: 3 * k)
                    .fill(Self.button)
                    .frame(width: 9 * k, height: 30 * k)
                    .offset(x: 104.5 * k)
                    .rotationEffect(.degrees(Double(angle)))
            }
            Circle()
                .fill(Tokens.watchBezel)
                .stroke(Self.edge, lineWidth: 1)
                .frame(width: 205 * k, height: 205 * k)
            Circle()
                .fill(Tokens.watchScreen)
                .frame(width: 188 * k, height: 188 * k)
            words
        }
        .frame(width: 218 * k, height: 258 * k)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(Copy.Onboarding.watchFaceTitle). \(Copy.Onboarding.watchFacePrompt)")
    }

    private var words: some View {
        ZStack {
            choice(Copy.Onboarding.watchFaceAllow, weight: .bold, color: Tokens.watchBezel)
                .offset(y: -53.5 * k)
            VStack(spacing: 6 * k) {
                Text(Copy.Onboarding.watchFaceTitle)
                    .font(.system(size: 11 * k, weight: .bold))
                    .kerning(0.3 * k)
                Text(Copy.Onboarding.watchFacePrompt)
                    .font(.system(size: 13 * k))
                    .lineSpacing(2 * k)
                    .multilineTextAlignment(.center)
                    .frame(width: 146 * k)
            }
            .foregroundStyle(Tokens.watchBezel)
            .offset(y: -4 * k)
            choice(
                Copy.Onboarding.watchFaceDecline, weight: .regular, color: Tokens.watchScreenMuted
            )
            .offset(y: 53.5 * k)
        }
    }

    private func choice(_ word: String, weight: Font.Weight, color: Color) -> some View {
        Text("\(word) ›")
            .font(.system(size: 12 * k, weight: weight))
            .foregroundStyle(color)
            .frame(width: 136 * k, alignment: .trailing)
    }
}

#Preview("Drawings") {
    VStack(spacing: 24) {
        HStack(spacing: 24) {
            ForEach([WatchShape.rectangular, .round], id: \.self) { shape in
                WatchTile(shape: shape, side: 52, inUse: true, face: .sound)
                WatchTile(shape: shape, side: 36)
                WatchGlyph(shape: shape, height: 22).foregroundStyle(Tokens.meta)
            }
        }
        RoundWatchFaceMock()
    }
    .padding()
    .background(Tokens.surface)
}
