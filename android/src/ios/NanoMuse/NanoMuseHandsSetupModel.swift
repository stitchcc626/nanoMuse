//
//  NanoMuseHandsSetupModel.swift
//  nanoMuse
//
//  The setup state for the in-app automation path, in the order poki asks for it:
//  Developer Mode, local connection (LocalDevVPN), the loopback shortcut, pairing this iPhone, the
//  developer disk image, UI Automation, and staying on in the background. Each step is checked
//  where the phone lets an app check it; the rest is the owner's confirmation.
//

import Foundation
import SwiftUI
import UIKit
import CoreLocation

enum NanoMuseHandsShortcut {
    /// The "Poki Loopback" shortcut: asks 127.0.0.1:47684/ready, and on false turns Wi-Fi and
    /// Cellular Data off and on around /reconnect. The same shared shortcut works here because the
    /// listener answers the same two endpoints.
    static let link = URL(string: "https://www.icloud.com/shortcuts/f8ff9cd906194fbf8a58ed51137f6c0a")!
    static let run = URL(string: "shortcuts://run-shortcut?name=Poki%20Loopback")!
}

@MainActor
final class NanoMuseHandsSetupModel: ObservableObject {
    static let shared = NanoMuseHandsSetupModel()

    enum LoopbackState: Equatable {
        case unknown, checking, working(Int), noAnswer, needsWiFi
    }
    enum PairingState: Equatable {
        case idle, advertising, pin(String), paired, failed(String)
    }
    enum DiskState: Equatable {
        case checking, missing, downloading(String), downloaded(String), ready(String), failed(String)
    }
    enum SessionState: Equatable {
        case idle, preparing(String), ready(String), needsAttention(String)
    }

    @Published var loopback: LoopbackState = .unknown
    @Published var pairing: PairingState = .idle
    @Published var pairingVerified = false
    @Published var disk: DiskState = .checking
    @Published var session: SessionState = .idle
    @Published var locationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var shortcutLastAt: Date?
    @Published private(set) var shortcutLastWorked = false

    private var nativePairing: NanoMuseHandsNativePairing?
    private var didActivate = false

    static var supportsOnDevicePairing: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }

    private init() {
        shortcutLastAt = UserDefaults.standard.object(forKey: "nanomuse.hands.shortcut.at") as? Date
        shortcutLastWorked = UserDefaults.standard.bool(forKey: "nanomuse.hands.shortcut.ok")
        locationStatus = NanoMuseHandsBackgroundKeeper.shared.status
        NotificationCenter.default.addObserver(forName: NanoMuseHandsBackgroundKeeper.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshLocation() }
        }
    }

    /// Called when the Hands settings page appears: starts the shortcut listener and refreshes.
    func activate() {
        if !didActivate {
            didActivate = true
            let listener = NanoMuseHandsLoopbackListener.shared
            listener.onReady = { [weak self] in
                let result = await NanoMuseHandsLoopback.check()
                await MainActor.run {
                    self?.loopback = result.ok ? .working(result.ms) : .noAnswer
                    if !result.ok { self?.noteShortcut(worked: false) }
                }
                return result.ok
            }
            listener.onReconnect = { [weak self] in
                guard let self else { return false }
                return await self.reconnect()
            }
            listener.start()
        }
        refreshAll()
    }

    func refreshAll() {
        checkLoopback()
        refreshDisk()
        refreshLocation()
    }

    /// The one line the settings page shows about the automation session.
    var sessionNote: String? {
        switch session {
        case .idle: return nil
        case .preparing(let step): return step
        case .ready(let text): return text
        case .needsAttention(let text): return text
        }
    }

    // MARK: Local connection

    func checkLoopback() {
        loopback = .checking
        Task {
            let wifi = NanoMuseHandsLoopback.wifiUp()
            var result = await NanoMuseHandsLoopback.check()
            if result.ok {
                poki_set_remote_pairing_port(49152)
            } else if wifi, let moved = await NanoMuseHandsLoopback.findMovedPort(besides: 49152) {
                poki_set_remote_pairing_port(moved)
                result = NanoMuseHandsLoopback.ProbeResult(ok: true, ms: result.ms)
            }
            if !result.ok && !wifi {
                loopback = .needsWiFi
            } else {
                loopback = result.ok ? .working(result.ms) : .noAnswer
            }
        }
    }

    func reconnect() async -> Bool {
        let wifi = NanoMuseHandsLoopback.wifiUp()
        var result = await NanoMuseHandsLoopback.check()
        if !result.ok, wifi, let moved = await NanoMuseHandsLoopback.findMovedPort(besides: 49152) {
            poki_set_remote_pairing_port(moved)
            result = NanoMuseHandsLoopback.ProbeResult(ok: true, ms: result.ms)
        }
        if !result.ok && !wifi {
            loopback = .needsWiFi
        } else {
            loopback = result.ok ? .working(result.ms) : .noAnswer
        }
        noteShortcut(worked: result.ok)
        return result.ok
    }

    private func noteShortcut(worked: Bool) {
        shortcutLastAt = Date()
        shortcutLastWorked = worked
        UserDefaults.standard.set(shortcutLastAt, forKey: "nanomuse.hands.shortcut.at")
        UserDefaults.standard.set(worked, forKey: "nanomuse.hands.shortcut.ok")
    }

    // MARK: Pairing

    func startPairing() {
        guard Self.supportsOnDevicePairing else {
            pairing = .failed("Pairing on the phone itself needs iOS 27. This iPhone runs iOS " + UIDevice.current.systemVersion + ". Make a pairing file on a computer (Poki Setup, pymobiledevice3, StikPair or jitterbugpair) and import it below.")
            return
        }
        let native = NanoMuseHandsNativePairing()
        nativePairing = native
        pairing = .advertising
        do {
            try native.start(hostName: "nanoMuse", saveTo: NanoMuseHandsFiles.pairingFile) { [weak self] value in
                Task { @MainActor in self?.handlePairing(value) }
            }
        } catch {
            pairing = .failed(error.localizedDescription)
        }
    }

    func cancelPairing() {
        nativePairing?.cancel()
        nativePairing = nil
        pairing = .idle
    }

    private func handlePairing(_ value: [String: Any]) {
        guard let event = value["event"] as? String else { return }
        switch event {
        case "advertise":
            pairing = .advertising
        case "pin":
            pairing = .pin(value["pin"] as? String ?? "")
        case "paired":
            pairing = .paired
            pairingVerified = false
            if let path = value["path"] as? String,
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                try? data.write(to: NanoMuseHandsFiles.pairingFile, options: .atomic)
            }
            nativePairing = nil
        case "failed":
            pairing = .failed(value["detail"] as? String ?? "Pairing failed.")
            nativePairing = nil
        default:
            break
        }
    }

    func importPairing(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else {
                pairing = .failed("That file is empty.")
                return
            }
            try data.write(to: NanoMuseHandsFiles.pairingFile, options: .atomic)
            pairing = .idle
            pairingVerified = false
        } catch {
            pairing = .failed("Could not import the pairing file: " + error.localizedDescription)
        }
    }

    // MARK: Developer disk image

    func refreshDisk() {
        if case .downloading = disk { return }
        disk = .checking
        Task.detached(priority: .userInitiated) {
            let build = try? NanoMuseHandsDiskImage.verify(NanoMuseHandsFiles.ddiDirectory)
            let ready = NanoMuseHandsFiles.ddiMarkerPresent || NanoMuseInProcessHands.frameworksAvailable()
            let state: DiskState = build.map { ready ? .ready($0) : .downloaded($0) } ?? .missing
            await MainActor.run {
                if case .downloading = self.disk { return }
                self.disk = state
            }
        }
    }

    func downloadDDI() {
        if case .downloading = disk { return }
        disk = .downloading("Starting…")
        Task.detached(priority: .userInitiated) {
            do {
                let build = try await NanoMuseHandsDiskImage.ensure(in: NanoMuseHandsFiles.ddiDirectory) { step in
                    Task { @MainActor in
                        if case .downloading = self.disk { self.disk = .downloading(step) }
                    }
                }
                await MainActor.run {
                    let ready = NanoMuseHandsFiles.ddiMarkerPresent || NanoMuseInProcessHands.frameworksAvailable()
                    self.disk = ready ? .ready(build) : .downloaded(build)
                }
            } catch {
                await MainActor.run {
                    self.disk = .failed("Download failed. Check that this iPhone can reach GitHub, then try again.")
                }
            }
        }
    }

    // MARK: Automation session

    func startAutomation() {
        guard NanoMuseHandsFiles.hasPairingFile else {
            session = .needsAttention("No pairing file yet. Pair this iPhone below, or import a pairing file.")
            return
        }
        if case .preparing = session { return }
        session = .preparing("Connecting to the phone's developer services…")
        let pairingFile = NanoMuseHandsFiles.pairingFile
        let ddi = NanoMuseHandsFiles.ddiDirectory
        Task.detached(priority: .userInitiated) {
            let result = await NanoMuseHandsWorker.run {
                NanoMuseHandsNative.prepareDDI(pairingFile: pairingFile, ddiDir: ddi)
            }
            guard result["ok"] as? Bool == true else {
                let code = result["code"] as? String ?? ""
                let detail = result["detail"] as? String ?? "unknown error"
                let fix = result["fix"] as? String ?? ""
                let message = [detail, fix].filter { !$0.isEmpty }.joined(separator: " ")
                await MainActor.run {
                    if code == "pairing" { self.pairingVerified = false }
                    self.session = .needsAttention(message)
                }
                return
            }
            await MainActor.run {
                self.pairingVerified = true
                self.session = .preparing("Opening the automation session…")
                NanoMuseHandsBackgroundKeeper.shared.start()
            }
            let prep = await NanoMuseHandsWorker.run { NanoMuseInProcessHands.prepare() }
            let opened = prep["ok"] as? Bool == true
            await MainActor.run {
                if opened {
                    self.session = .ready("Automation is ready. Ask the agent to look at the screen.")
                    if let build = try? NanoMuseHandsDiskImage.verify(ddi) { self.disk = .ready(build) }
                } else {
                    let detail = prep["detail"] as? String ?? (prep["code"] as? String ?? "unknown error")
                    self.session = .needsAttention("The automation session did not open: " + detail + ". Check UI Automation in Settings > Developer, and enter the iPhone passcode if iOS asks for it.")
                }
            }
        }
    }

    func stopAutomation() {
        NanoMuseHandsBackgroundKeeper.shared.stop()
        Task {
            await NanoMuseHandsAutoSession.shared.reset()
            await NanoMuseHandsWorker.run { NanoMuseInProcessHands.close() }
        }
        session = .idle
    }

    // MARK: Background

    func refreshLocation() {
        locationStatus = NanoMuseHandsBackgroundKeeper.shared.status
        if locationStatus == .authorizedAlways {
            NanoMuseHandsBackgroundKeeper.shared.start()
        }
    }

    func requestLocation() {
        NanoMuseHandsBackgroundKeeper.shared.requestAlways()
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    func openSystemSettings() {
        if let url = URL(string: "App-prefs:") {
            UIApplication.shared.open(url)
        }
    }
}
