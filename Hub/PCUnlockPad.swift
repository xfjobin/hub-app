import SwiftUI
import UIKit

/// The Unlock PC prompt, styled like the iPhone's own passcode screen: dots and a number pad for the
/// Windows PIN, or "Use password" for a text field when Windows asks for a password. Whatever is typed
/// is handed straight back to HubPC (sealed to the PC, never stored). Only the last mode is remembered.
struct PCUnlockPad: View {
    let done: (String?) -> Void

    @AppStorage("pcUnlockMode") private var mode = "pin"
    @State private var code = ""
    @State private var password = ""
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
                Text("Sealed to your PC, never kept")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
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
                if code.isEmpty {
                    ForEach(0..<4, id: \.self) { _ in Circle().stroke(.white.opacity(0.85), lineWidth: 1.3).frame(width: 13, height: 13) }
                } else {
                    ForEach(0..<code.count, id: \.self) { _ in Circle().fill(.white).frame(width: 13, height: 13) }
                }
            }
            .frame(height: 20)
            .padding(.top, 26)
            .animation(.easeOut(duration: 0.12), value: code.count)

            Button { submit(code) } label: {
                Text("Unlock")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 28).padding(.vertical, 10)
                    .background(Capsule().fill(.white))
            }
            .opacity(code.count >= 4 ? 1 : 0)
            .disabled(code.count < 4)
            .padding(.top, 18)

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
            guard code.count < 16 else { return }
            code.append(digit)
            tap()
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
                .disabled(password.isEmpty)
            }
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
        guard !s.isEmpty else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        done(s)
    }

    private func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

/// The key lights up while held, like the iPhone pad.
private struct PadPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(Circle().fill(.white.opacity(configuration.isPressed ? 0.35 : 0)))
            .animation(.easeOut(duration: configuration.isPressed ? 0.02 : 0.25), value: configuration.isPressed)
    }
}
