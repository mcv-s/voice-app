import SwiftUI
import UIKit

struct PortraitFlip: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var flipped = false

    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(flipped ? 180 : 0))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: flipped)
            .task(id: scenePhase) {
                guard UIDevice.current.userInterfaceIdiom == .phone, scenePhase == .active else { return }
                let device = UIDevice.current
                device.beginGeneratingDeviceOrientationNotifications()
                defer { device.endGeneratingDeviceOrientationNotifications() }
                let changes = NotificationCenter.default.notifications(named: UIDevice.orientationDidChangeNotification)
                update(device.orientation)
                for await _ in changes { update(device.orientation) }
            }
    }

    @MainActor
    private func update(_ orientation: UIDeviceOrientation) {
        guard orientation == .portrait || orientation == .portraitUpsideDown else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        // Face ID iPhones have a home indicator and UIKit ignores their upside-down mask.
        // Leave native rotation to UIKit on iPhones with a Home button.
        let usesHomeIndicator = (window?.safeAreaInsets.bottom ?? 0) > 0
        flipped = usesHomeIndicator && orientation == .portraitUpsideDown
    }
}
