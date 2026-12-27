import Receiver
import SwiftUI

/// The check on a watch that was just added.
struct WatchReadyBadge: View {
    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(Tokens.good, in: Circle())
            .padding(3)
            .background(Tokens.ground, in: Circle())
    }
}

/// A watch drawn as an object, with its strap and case, for the screens where one is being set up.
/// `WatchGlyph` is the symbol; this is the thing itself. In the tones of `RoundWatchFaceMock`.
struct WatchPicture: View {
    let shape: WatchShape
    let height: CGFloat
    /// Shows the time, as a watch that is up and running does.
    var showsTime = false

    /// Drawn in a box of 120 × 150, with the case's middle at its middle.
    private var k: CGFloat { height / 150 }

    var body: some View {
        ZStack {
            switch shape {
            case .round:
                strap(width: 46, height: 38, from: 54)
                ForEach([-33, 0, 33, 180], id: \.self) { angle in
                    button.offset(x: 48 * k).rotationEffect(.degrees(Double(angle)))
                }
                Circle()
                    .fill(Tokens.watchBezel)
                    .frame(width: 95 * k, height: 95 * k)
                Circle().fill(Tokens.watchScreen).frame(width: 82 * k, height: 82 * k)
            case .rectangular:
                strap(width: 56, height: 28, from: 59)
                button.offset(x: -43.5 * k)
                ForEach([-23, 0, 23], id: \.self) { y in
                    button.offset(x: 43.5 * k, y: CGFloat(y) * k)
                }
                RoundedRectangle(cornerRadius: 19 * k)
                    .fill(Tokens.watchBezel)
                    .frame(width: 86 * k, height: 100 * k)
                RoundedRectangle(cornerRadius: 9 * k)
                    .fill(Tokens.watchScreen)
                    .frame(width: 68 * k, height: 80 * k)
            }
            if showsTime {
                Text(.now, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                    .font(.system(size: 20 * k, weight: .semibold))
                    .kerning(-0.3 * k)
                    .foregroundStyle(Tokens.watchInk)
            }
        }
        .frame(width: 120 * k, height: height)
        .accessibilityHidden(true)
    }

    private var button: some View {
        RoundedRectangle(cornerRadius: 2 * k)
            .fill(Tokens.watchBezel)
            .frame(width: 6 * k, height: 16 * k)
    }

    /// Both ends, each running in under the case.
    private func strap(width: CGFloat, height: CGFloat, from middle: CGFloat) -> some View {
        ForEach([-1.0, 1.0], id: \.self) { side in
            UnevenRoundedRectangle(
                topLeadingRadius: side < 0 ? 6 * k : 0, bottomLeadingRadius: side > 0 ? 6 * k : 0,
                bottomTrailingRadius: side > 0 ? 6 * k : 0, topTrailingRadius: side < 0 ? 6 * k : 0
            )
            .fill(Tokens.watchStrap)
            .frame(width: width * k, height: height * k)
            .offset(y: middle * side * k)
        }
    }
}
