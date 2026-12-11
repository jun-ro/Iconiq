import SwiftUI

/// One place for colour, type and motion. Values come from `docs/design/mockup.html`.
enum IQ {
    // MARK: Colour (matte, near-black, surfaces separate by fill)
    static let bg = Color(red: 6 / 255, green: 6 / 255, blue: 7 / 255)
    static let surface = Color(red: 23 / 255, green: 24 / 255, blue: 26 / 255)      // #17181a
    static let raised = Color(red: 34 / 255, green: 35 / 255, blue: 39 / 255)       // #222327
    static let chipFill = Color(red: 28 / 255, green: 29 / 255, blue: 32 / 255)     // #1c1d20
    static let avatarFill = Color(red: 52 / 255, green: 54 / 255, blue: 59 / 255)   // #34363b
    static let cream = Color(red: 1.0, green: 246 / 255, blue: 234 / 255)           // #fff6ea
    static let softInk = Color(red: 216 / 255, green: 210 / 255, blue: 200 / 255)   // #d8d2c8
    static let muted = Color(red: 179 / 255, green: 174 / 255, blue: 166 / 255)     // #b3aea6
    static let orange = Color(red: 1.0, green: 154 / 255, blue: 60 / 255)           // #ff9a3c
    static let orangeSelected = Color(red: 240 / 255, green: 149 / 255, blue: 74 / 255) // #f0954a
    static let orangeDark = Color(red: 26 / 255, green: 13 / 255, blue: 2 / 255)    // #1a0d02
    static let orangeTextOnSelected = Color(red: 84 / 255, green: 41 / 255, blue: 10 / 255)
    static let grabber = Color(red: 74 / 255, green: 75 / 255, blue: 80 / 255)
    static let dropTop = Color(red: 247 / 255, green: 165 / 255, blue: 90 / 255)    // #f7a55a
    static let dropBottom = Color(red: 232 / 255, green: 133 / 255, blue: 58 / 255) // #e8853a
    static let coolTop = Color(red: 165 / 255, green: 161 / 255, blue: 155 / 255)   // #a5a19b
    static let coolBottom = Color(red: 141 / 255, green: 137 / 255, blue: 131 / 255) // #8d8983
    static let discFill = Color(red: 10 / 255, green: 8 / 255, blue: 8 / 255)

    static func mixed(_ a: Color, _ b: Color, _ t: Double) -> Color {
        // Only used with known matte pairs; fall back to `a` blending via opacity overlay elsewhere.
        t < 0.5 ? a : b
    }

    // MARK: Radii
    static let radiusCard: CGFloat = 20
    static let radiusButton: CGFloat = 16
    static let radiusChip: CGFloat = 99

    // MARK: Type (semibold or heavier everywhere; scales with Dynamic Type)
    static let title = Font.system(.headline, design: .rounded, weight: .bold)
    static let titleSmall = Font.system(.subheadline, design: .rounded, weight: .bold)
    static let body = Font.system(.body, design: .rounded, weight: .semibold)
    static let bodyBold = Font.system(.body, design: .rounded, weight: .bold)
    static let rowTitle = Font.system(.subheadline, design: .rounded, weight: .bold)
    static let caption = Font.system(.footnote, design: .rounded, weight: .semibold)
    static let captionBold = Font.system(.footnote, design: .rounded, weight: .bold)
    static let liveText = Font.system(.title3, design: .rounded, weight: .heavy)
    static let liveTextOther = Font.system(.body, design: .rounded, weight: .bold)
    static let sheetTitle = Font.system(.title2, design: .rounded, weight: .heavy)
    static let clock = Font.system(.subheadline, design: .rounded, weight: .bold).monospacedDigit()
    static let ascii = Font.system(size: 11.5, weight: .heavy, design: .monospaced)

    // MARK: Motion
    static let splitSpring = Animation.spring(response: 0.55, dampingFraction: 0.82)
    static let settleSpring = Animation.spring(response: 0.35, dampingFraction: 0.9)
    static let fade = Animation.easeOut(duration: 0.35)
    static let holdSeconds: Double = 0.8          // hold-to-finish duration (mockup: 1.25/s)
    static let quickTapSeconds: Double = 0.3
}

extension View {
    /// Thick continuous-stroke icon button matching the mockup top bars.
    @ViewBuilder
    func iqIconButton(size: CGFloat = 42) -> some View {
        self
            .frame(width: size, height: size)
            .background(IQ.surface, in: RoundedRectangle(cornerRadius: IQ.radiusButton, style: .continuous))
            .foregroundStyle(IQ.softInk)
    }
}
