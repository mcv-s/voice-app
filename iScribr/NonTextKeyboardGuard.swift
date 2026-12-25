import SwiftUI
import UIKit

/// Buttons, menus, and read-only views must not summon the software keyboard.
/// Text fields, editable transcripts, search fields, and system text-entry dialogs keep normal input.
struct NonTextKeyboardGuard: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { GuardView() }
    func updateUIView(_ uiView: UIView, context: Context) {}
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) { (uiView as? GuardView)?.detach() }

    private final class GuardView: UIView, UIGestureRecognizerDelegate {
        private var observer: NSObjectProtocol?
        private var touchObserver: UITapGestureRecognizer?
        private weak var observedWindow: UIWindow?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            observedWindow = window
            let gesture = UITapGestureRecognizer(target: self, action: #selector(observeTap))
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            window.addGestureRecognizer(gesture); touchObserver = gesture
            observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.validateKeyboardFocus() }
            }
        }
        func detach() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let touchObserver { observedWindow?.removeGestureRecognizer(touchObserver) }
            observer = nil; touchObserver = nil; observedWindow = nil
        }
        @objc private func observeTap() {}
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            InferenceCalibration.shared.interacted()
            var view = touch.view
            while let current = view {
                if isTextEntry(current) { return false }
                view = current.superview
            }
            observedWindow?.endEditing(true)
            return false // Observe only; every system control receives its normal tap.
        }
        private func validateKeyboardFocus() {
            let probe = KeyboardResponderProbe()
            UIApplication.shared.sendAction(#selector(UIResponder.iscribrReportKeyboardResponder(_:)), to: nil, from: probe, for: nil)
            guard let view = probe.responder as? UIView, isTextEntry(view), isVisible(view) else {
                observedWindow?.endEditing(true)
                return
            }
        }
        private func isTextEntry(_ view: UIView) -> Bool {
            if let field = view as? UITextField { return field.isEnabled }
            if let text = view as? UITextView { return text.isEditable }
            return false
        }
        private func isVisible(_ view: UIView) -> Bool {
            guard let window = view.window, view.bounds.width > 8, view.bounds.height > 8 else { return false }
            var ancestor: UIView? = view
            while let current = ancestor {
                if current.isHidden || current.alpha < 0.01 { return false }
                ancestor = current.superview
            }
            return view.convert(view.bounds, to: window).intersects(window.bounds)
        }
    }
}
private final class KeyboardResponderProbe: NSObject {
    weak var responder: UIResponder?
}
private extension UIResponder {
    @objc func iscribrReportKeyboardResponder(_ sender: KeyboardResponderProbe) { sender.responder = self }
}
