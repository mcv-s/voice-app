import SwiftUI
import UIKit

enum VoiceTheme {
    static let background = adaptive(light: UIColor(red: 0.97, green: 0.98, blue: 0.96, alpha: 1), dark: UIColor(red: 0.025, green: 0.075, blue: 0.055, alpha: 1))
    static let surface = adaptive(light: .white, dark: UIColor(red: 0.055, green: 0.14, blue: 0.105, alpha: 1))
    static let button = Color(red: 0.10, green: 0.36, blue: 0.26)
    static let accent = adaptive(light: UIColor(red: 0.10, green: 0.36, blue: 0.26, alpha: 1), dark: UIColor(red: 0.43, green: 0.83, blue: 0.62, alpha: 1))
    private static func adaptive(light: UIColor, dark: UIColor) -> Color { Color(UIColor { $0.userInterfaceStyle == .dark ? dark : light }) }
    static func speaker(_ index: Int?) -> Color {
        guard let index else { return .primary }
        return [accent, Color.blue, Color.orange, Color.purple, Color.cyan, Color.pink][index % 6]
    }
}

