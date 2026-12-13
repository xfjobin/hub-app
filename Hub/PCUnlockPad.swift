import SwiftUI
import UIKit

/// What one try at unlocking came to: a wrong PIN keeps the pad open for another try; anything else
/// closes it with that reply.
enum PCUnlockOutcome { case wrong, finished([String: Any]) }

/// The Unlock PC prompt, styled like the iPhone's own passcode screen: dots and a number pad for the
/// Windows PIN that tries it as soon as the last digit is in, or "Use password" for a text field when
/// Windows asks for a password. A wrong PIN shakes the dots and clears them, like the iPhone. Whatever is
/// typed goes straight to HubPC (sealed to the PC, never stored). Only the mode and PIN length are kept.
struct PCUnlockPad: View {
    let attempt: (String) async -> PCUnlockOutcome
    let done: ([String: Any]?) -> Void

    @AppStorage("pcUnlockMode") private var mode = "pin"
    @AppStorage("pcPinLength") private var pinLength = 4
    @State private var code = ""
    @State private var password = ""
    @State private var busy = false
    @State private var wrong = false
    @State private var shakes: CGFloat = 0
    @FocusState private var pwFocused: Bool

    private let keys: [(String, String)] = [("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"),
                                            ("6", "MNO"), ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")]

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 0) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.top, 36)
                Text(mode == "pin" ? "Enter your PC PIN" : "Enter your PC password")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.white)
                    .padding(.top, 14)
                Text(busy && !wrong ? "Unlocking…" : wrong ? (mode == "pin" ? "Wrong PIN, try again" : "Wrong password, try again") : "Sealed to your PC, never kept")
                    .font(.footnote)
                    .foregroundStyle(wrong ? Color(red: 1, green: 0.42, blue: 0.4) : .white.opacity(0.55))
                    .padding(.top, 4)
                if mode == "pin" { pinBody } else { passwordBody }
            }
            .padding(.horizontal, 24)
        }
        .preferredColorScheme(.dark)
        .animation(.easeOut(duration: 0.18), value: mode)
    }

    // MARK: PIN

    private var pinBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                ForEach(0..<max(pinLength, code.count), id: \.self) { i in
                    ZStack {
                        Circle().stroke(.white.opacity(0.85), lineWidth: 1.3)
                        Circle().fill(.white).opacity(i < code.count ? 1 : 0)
                    }
                    .frame(width: 13, height: 13)
                }
            }
            .frame(height: 20)
            .modifier(Shake(amount: shakes))
            .padding(.top, 26)
            .animation(.easeOut(duration: 0.1), value: code.count)

            ProgressView().tint(.white)
                .opacity(busy && !wrong ? 1 : 0)
                .frame(height: 40)
                .padding(.top, 14)

            Spacer(minLength: 12)

            VStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { r in
                    HStack(spacing: 24) { ForEach(0..<3, id: \.self) { c in key(keys[r * 3 + c].0, keys[r * 3 + c].1) } }
                }
                HStack(spacing: 24) {
                    Color.clear.frame(width: 80, height: 80)
                    key("0", "")
                    Color.clear.frame(width: 80, height: 80)
                }
            }

            HStack {
                Button("Use password") { code = ""; mode = "password" }
                Spacer()
                Button(code.isEmpty ? "Cancel" : "Delete") {
                    if code.isEmpty { done(nil) } else { code.removeLast(); tap() }
                }
                .disabled(busy)
            }
            .font(.system(size: 17))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.top, 26)
            .padding(.bottom, 26)
        }
    }

    private func key(_ digit: String, _ letters: String) -> some View {
        Button {
            guard !busy, code.count < pinLength else { return }
            code.append(digit)
            wrong = false
            tap()
            if code.count == pinLength { submit(code) }   // the last digit tries it, no Unlock button
        } label: {
            VStack(spacing: 0) {
                Text(digit).font(.system(size: 36, weight: .regular))
                if !letters.isEmpty {
                    Text(letters).font(.system(size: 10, weight: .semibold)).tracking(2)
                }
            }
            .foregroundStyle(.white)
            .frame(width: 80, height: 80)
            .background(Circle().fill(.white.opacity(0.16)))
            .contentShape(Circle())
        }
        .buttonStyle(PadPress())
        .disabled(busy)
        .accessibilityLabel(digit)
    }

    // MARK: Password

    private var passwordBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .focused($pwFocused)
                    .onSubmit { if !password.isEmpty { submit(password) } }
                    .onChange(of: password) { _, _ in wrong = false }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.14)))
                Button { submit(password) } label: {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(password.isEmpty ? .white.opacity(0.4) : .black)
                        .frame(width: 46, height: 46)
                        .background(Circle().fill(password.isEmpty ? .white.opacity(0.14) : .white))
                }
                .disabled(password.isEmpty || busy)
            }
            .modifier(Shake(amount: shakes))
            .padding(.top, 26)

            HStack {
                Button("Use PIN") { password = ""; mode = "pin" }
                Spacer()
                Button("Cancel") { done(nil) }
            }
            .font(.system(size: 17))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.top, 22)
            Spacer()
        }
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { pwFocused = true } }
    }

    // MARK: -

    private func submit(_ s: String) {
        guard !s.isEmpty, !busy else { return }
        busy = true
        Task { @MainActor in
            let outcome = await attempt(s)
            switch outcome {
            case .wrong:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                wrong = true
                withAnimation(.linear(duration: 0.4)) { shakes += 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { code = ""; password = ""; busy = false }
                if mode == "password" { pwFocused = true }
            case .finished(let reply):
                busy = false
                if (reply["result"] as? String) == "unlocked" {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                done(reply)
            }
        }
    }

    private func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

/// The iPhone's wrong-passcode shake: a few quick swings left and right, back to centre.
private struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(amount * .pi * 6), y: 0))
    }
}

/// The key lights up while held, like the iPhone pad.
private struct PadPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(Circle().fill(.white.opacity(configuration.isPressed ? 0.35 : 0)))
            .animation(.easeOut(duration: configuration.isPressed ? 0.02 : 0.25), value: configuration.isPressed)
    }
}
