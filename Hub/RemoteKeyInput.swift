import SwiftUI
import UIKit

// PC Remote, part 4: "live keys". While on, every key pressed on the iPhone keyboard goes straight
// to the PC (letters as typed, Delete as Backspace, Return as Enter), for terminals and games of
// arrow-key menus where a text box would get in the way.

struct RemoteKeyInput: UIViewRepresentable {
    @Binding var active: Bool
    let onText: (String) -> Void
    let onDelete: () -> Void

    func makeUIView(context: Context) -> KeyCatcher {
        let v = KeyCatcher()
        v.onText = onText
        v.onDelete = onDelete
        v.onResign = { DispatchQueue.main.async { active = false } }
        return v
    }

    func updateUIView(_ v: KeyCatcher, context: Context) {
        v.onText = onText
        v.onDelete = onDelete
        if active, !v.isFirstResponder {
            DispatchQueue.main.async { v.becomeFirstResponder() }
        } else if !active, v.isFirstResponder {
            DispatchQueue.main.async { v.resignFirstResponder() }
        }
    }
}

final class KeyCatcher: UIView, UIKeyInput, UITextInputTraits {
    var onText: (String) -> Void = { _ in }
    var onDelete: () -> Void = {}
    var onResign: () -> Void = {}

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }   // so Delete always reaches us

    func insertText(_ text: String) { onText(text) }
    func deleteBackward() { onDelete() }

    override func resignFirstResponder() -> Bool {
        let r = super.resignFirstResponder()
        onResign()
        return r
    }
}
