//
//  NanoMuseHandsAutoSession.swift
//  nanoMuse
//
//  The iPhone automation is enabled by the AI, not by a switch: the first time a hands tool is
//  called in a chat, this prepares it — mounting the developer disk image through the Rust
//  launcher (large-stack worker) and opening PKInProcess's session — and reports why when it
//  cannot. Later calls reuse the open session; PKInProcess.prepare() inside every look/do keeps
//  reusing or reopening it.
//

import Foundation

actor NanoMuseHandsAutoSession {
    static let shared = NanoMuseHandsAutoSession()

    private var ready = false

    /// Makes sure the developer disk image is mounted and the automation session is open.
    /// Returns nil when the phone is ready, or the reason it is not (for the tool result).
    func ensureReady() async -> String? {
        if ready { return nil }
        guard NanoMuseHandsFiles.hasPairingFile else {
            return "the iPhone automation is not set up yet: open Settings, Hands and pair this iPhone (no pairing file found)."
        }
        let pairing = NanoMuseHandsFiles.pairingFile
        let ddi = NanoMuseHandsFiles.ddiDirectory
        let result = await NanoMuseHandsWorker.run {
            NanoMuseHandsNative.prepareDDI(pairingFile: pairing, ddiDir: ddi)
        }
        guard result["ok"] as? Bool == true else {
            let detail = result["detail"] as? String ?? "unknown error"
            let fix = result["fix"] as? String ?? ""
            let message = [detail, fix].filter { !$0.isEmpty }.joined(separator: " ")
            return "the iPhone automation could not be prepared: " + message
        }
        let prep = await NanoMuseHandsWorker.run { NanoMuseInProcessHands.prepare() }
        guard prep["ok"] as? Bool == true else {
            let detail = prep["detail"] as? String ?? (prep["code"] as? String ?? "unknown error")
            return "the automation session did not open: " + detail
        }
        ready = true
        await MainActor.run {
            let setup = NanoMuseHandsSetupModel.shared
            setup.pairingVerified = true
            setup.session = .ready("Automation is ready. Ask the agent to look at the screen.")
            NanoMuseHandsBackgroundKeeper.shared.start()
        }
        return nil
    }
}
