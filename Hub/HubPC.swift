import Foundation
import LocalAuthentication
import SwiftUI
import UIKit

/// The PC buttons in the Hub page's PC pop-up (Settings > PC), sent over the same sealed PC Remote
/// link as the remote itself (RemoteCore.swift), so they need this iPhone to be paired.
///   state     -> {paired, pc_locked, dark, unlock_ready}
///   lock      -> the Windows lock screen
///   dark/light-> screens dark at the PC, or back on
///   unlock    -> asks for the Windows PIN on a native pad, or a password (the page never sees it), Face ID, then
///                the PC's unlock helper types it on the lock screen
///   shutdown  -> Face ID, then Windows shuts down in 10 seconds
/// Replies {ok: true, ...} or {ok: false, error, cancelled?}.
@MainActor
enum HubPC {
    static func run(_ action: String) async -> [String: Any] {
        guard let p = RemoteVault.load(), let client = try? RemoteClient(p) else {
            return action == "state" ? ["ok": true, "paired": false] : ["ok": false, "error": RemoteError.notPaired.localizedDescription]
        }
        do {
            switch action {
            case "state":
                let d = try await client.call("state", timeout: 8).dict
                return ["ok": true, "paired": true, "pc_locked": d["pc_locked"] as? Bool ?? false,
                        "dark": d["dark"] as? Bool ?? false, "unlock_ready": d["unlock_ready"] as? Bool ?? false]
            case "lock":
                _ = try await client.call("pc.lock")
                return ["ok": true, "pc_locked": true]
            case "dark", "light":
                _ = try await client.call("dark", ["on": action == "dark"])
                return ["ok": true, "dark": action == "dark"]
            case "shutdown":
                guard await faceID("Shut down your PC") else { return ["ok": false, "cancelled": true, "error": "Face ID didn't confirm it"] }
                _ = try await client.call("pc.shutdown")
                return ["ok": true]
            case "unlock":
                guard let pin = await askPin(), !pin.isEmpty else { return ["ok": false, "cancelled": true, "error": ""] }
                guard await faceID("Unlock your PC") else { return ["ok": false, "cancelled": true, "error": "Face ID didn't confirm it"] }
                let d = try await client.call("pc.unlock", ["pin": pin], timeout: 30).dict
                let r = d["result"] as? String ?? ""
                return ["ok": r == "unlocked", "result": r, "pc_locked": d["pc_locked"] as? Bool ?? (r != "unlocked")]
            default:
                return ["ok": false, "error": "unknown PC action \(action)"]
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private static func faceID(_ reason: String) async -> Bool {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    /// The iPhone-style PIN pad (PCUnlockPad.swift), with "Use password" for a text field. What's typed
    /// goes from here to the PC, sealed, and isn't kept.
    private static func askPin() async -> String? {
        guard let top = topController() else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var finished = false
            var host: UIViewController?
            let pad = PCUnlockPad { value in
                guard !finished else { return }
                finished = true
                host?.dismiss(animated: true) { host = nil; cont.resume(returning: value) }
            }
            let vc = UIHostingController(rootView: pad)
            vc.modalPresentationStyle = .overFullScreen
            vc.modalTransitionStyle = .crossDissolve
            vc.view.backgroundColor = .clear
            host = vc
            top.present(vc, animated: true)
        }
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }
}
