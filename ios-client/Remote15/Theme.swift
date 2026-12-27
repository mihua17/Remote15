import SwiftUI
import UIKit

/// Visual theme derived from the 月遥 (YueYao) app icon:
/// deep midnight navy sky + warm luminous orange glow + crescent moon cream.
enum YueYaoTheme {
    static let navyTop = Color(red: 0.055, green: 0.106, blue: 0.227)       // #0E1B3A
    static let navyBottom = Color(red: 0.027, green: 0.055, blue: 0.133)    // #070E22
    static let cardSurface = Color(red: 0.094, green: 0.157, blue: 0.306)   // #18284E
    static let cardElevated = Color(red: 0.125, green: 0.204, blue: 0.384)  // #203462
    static let fieldBackground = Color(red: 0.055, green: 0.098, blue: 0.204)

    static let warmGlow = Color(red: 1.0, green: 0.686, blue: 0.408)        // #FFAF68
    static let warmOrange = Color(red: 0.941, green: 0.486, blue: 0.267)    // #F07C44
    static let coralAccent = Color(red: 0.851, green: 0.345, blue: 0.231)   // #D9583B
    static let moonCream = Color(red: 1.0, green: 0.945, blue: 0.839)       // #FFF1D6

    static let textPrimary = Color(red: 0.969, green: 0.957, blue: 0.933)   // #F7F4EE
    static let textSecondary = Color(red: 0.616, green: 0.702, blue: 0.847) // #9DB3D8
    static let cardBorder = warmGlow.opacity(0.22)

    static let primaryGradient = LinearGradient(
        colors: [warmGlow, warmOrange],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let backgroundGradient = LinearGradient(
        colors: [navyTop, navyBottom],
        startPoint: .top,
        endPoint: .bottom
    )
}

struct YueYaoNightBackground: View {
    var body: some View {
        ZStack {
            YueYaoTheme.backgroundGradient
            RadialGradient(
                colors: [YueYaoTheme.warmGlow.opacity(0.18), Color.clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 320
            )
            RadialGradient(
                colors: [YueYaoTheme.warmOrange.opacity(0.10), Color.clear],
                center: .bottomLeading,
                startRadius: 10,
                endRadius: 280
            )
        }
        .ignoresSafeArea()
    }
}

enum YueYaoHaptics {
    static func light() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    static func medium() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
    }

    static func success() {
        let gen = UINotificationFeedbackGenerator()
        gen.notificationOccurred(.success)
    }

    static func warning() {
        let gen = UINotificationFeedbackGenerator()
        gen.notificationOccurred(.warning)
    }
}

extension Bundle {
    /// Loads the compiled AppIcon image from the app bundle when present.
    var appIconImage: UIImage? {
        if let icons = infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last,
           let img = UIImage(named: last) {
            return img
        }
        return UIImage(named: "AppIcon60x60")
    }
}
