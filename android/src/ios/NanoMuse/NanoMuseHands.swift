//
//  NanoMuseHands.swift
//  nanoMuse
//
//  Hands on iPhone: operating the whole phone, whichever app is on screen, the way poki does
//  (JosssphZhou/poki, AGPL-3.0): the in-process XCTest daemon session (PKInProcess) with
//  Automation Mode, the developer disk image, pairing and the local connection set up in
//  Settings, Hands. One mechanism for the whole phone: no runner app, no path picker.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum NanoMuseHands {
    /// How many elements hands_look lists at most, so a crowded screen cannot fill the context.
    static let maxElements = 120

    struct HandsError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

}


extension NanoMuseHands {
    // MARK: - Tree

    /// The accessibility tree flattened the way poki lists it: every visible element with a frame
    /// and something to say, one numbered line, its centre coordinates appended so the model can
    /// name a number in the next do call.
    struct Element {
        var type = "Other"
        var label = ""
        var value = ""
        var identifier = ""
        var frameX = 0.0
        var frameY = 0.0
        var frameW = 0.0
        var frameH = 0.0
        var enabled = true
        var selected = false
        var depth = 0

        var text: String {
            if !label.isEmpty, !value.isEmpty { return label + " = " + value }
            if !label.isEmpty { return label }
            if !value.isEmpty { return value }
            return identifier
        }
        var centreX: Double { frameX + frameW / 2 }
        var centreY: Double { frameY + frameH / 2 }

        var line: String {
            var states: [String] = []
            if !enabled { states.append("disabled") }
            if selected { states.append("selected") }
            let mark = states.isEmpty ? "" : " (" + states.joined(separator: ", ") + ")"
            let type = self.type.hasPrefix("XCUIElementType")
                ? String(self.type.dropFirst("XCUIElementType".count)) : self.type
            return type + mark + ": " + text
                + " [" + String(Int(frameX.rounded())) + "," + String(Int(frameY.rounded()))
                + "," + String(Int(frameW.rounded())) + "," + String(Int(frameH.rounded())) + "]"
        }
    }

    // MARK: - Agent tools

    // MARK: - Agent tools

    /// Hands runs through poki's in-process XCTest session (PKInProcess), which drives whatever
    /// is on the iPhone's screen, not only nanoMuse. Every PKInProcess call blocks, so it hops off
    /// the main actor to a worker queue.
    static func lookAny() async -> String {
        if let why = await NanoMuseEnvironmentSwitch.shared.allow(.iphone) {
            return "Hands look failed: " + why
        }
        if let why = await NanoMuseHandsAutoSession.shared.ensureReady() {
            return "Hands look failed: " + why
        }
        return await NanoMuseHandsWorker.run {
            NanoMuseInProcessHands.look()
        }
    }

    static func doAny(_ arguments: String) async -> String {
        if let why = await NanoMuseEnvironmentSwitch.shared.allow(.iphone) {
            return "Hands action failed: " + why
        }
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Hands action failed: arguments must be a JSON object."
        }
        // The AI enables the automation by using it: the first hands call prepares the disk image
        // and opens the session when nothing is set up yet.
        if let why = await NanoMuseHandsAutoSession.shared.ensureReady() {
            return "Hands action failed: " + why
        }
        var actions: [String] = []
        if let tap = object["tap"] {
            let resolved = await resolvePoint(tap, action: "tap")
            if let why = resolved.error { return why }
            guard let point = resolved.point else { return "Hands action failed: tap needs a valid point." }
            let x = point.x, y = point.y
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.tap(x, y)
            })
        }
        if let hold = object["longpress"] {
            let resolved = await resolvePoint(hold, action: "longpress")
            if let why = resolved.error { return why }
            guard let point = resolved.point else { return "Hands action failed: longpress needs a valid point." }
            let x = point.x, y = point.y
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.longPress(x, y)
            })
        }
        if let double = object["doubletap"] {
            let resolved = await resolvePoint(double, action: "doubletap")
            if let why = resolved.error { return why }
            guard let point = resolved.point else { return "Hands action failed: doubletap needs a valid point." }
            let x = point.x, y = point.y
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.doubleTap(x, y)
            })
        }
        if let text = object["type"] as? String {
            let value = text
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.type(value)
            })
        }
        if let key = object["key"] as? String {
            let value = keyText(key)
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.type(value)
            })
        }
        if let swipe = object["swipe"] {
            let direction = swipeDirection(swipe)
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.swipe(direction)
            })
        }
        if let launch = object["launch"] as? String {
            let value = launch
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.launch(value)
            })
        }
        if let button = object["button"] as? String {
            let value = button
            actions.append(await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.press(value)
            })
        }
        if let rawWait = object["wait"], let wait = numberValue(rawWait), wait.isFinite {
            let ms = max(0, min(Int(wait.rounded()), 10_000))
            if ms > 0 { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
            actions.append("waited " + String(ms) + " ms")
        }
        guard !actions.isEmpty else {
            return "Hands action failed: no action given. Use tap, longpress, doubletap, type, key, swipe, launch, button or wait."
        }
        return "Hands did: " + actions.joined(separator: "; ") + ". Call hands_look to see the result."
    }

    private static func swipeDirection(_ spec: Any) -> String {
        if let text = spec as? String { return text }
        if let object = spec as? [String: Any] {
            return object["direction"] as? String ?? object["in"] as? String ?? "up"
        }
        return "up"
    }

    /// Resolves a hands_look element number or an [x, y] point (either as a model sends them,
    /// number or text) to screen coordinates, or the sentence to give the model.
    private static func resolvePoint(_ spec: Any, action: String) async -> (point: (x: Double, y: Double)?, error: String?) {
        guard let target = tapTarget(spec) else {
            return (nil, "Hands action failed: " + action + " needs an element number from hands_look (for example \"7\") or an [x, y] point (for example \"[120, 240]\"); got " + String(describing: spec) + ".")
        }
        if let number = target.number {
            let tree = await NanoMuseHandsWorker.run {
                NanoMuseInProcessHands.look()
            }
            let elements = parseLines(tree)
            guard number <= elements.count else {
                return (nil, "Hands action failed: no element numbered " + String(number) + "; call hands_look first.")
            }
            return ((elements[number - 1].x, elements[number - 1].y), nil)
        }
        guard let x = target.x, let y = target.y else {
            return (nil, "Hands action failed: " + action + " needs a valid point.")
        }
        return ((x, y), nil)
    }

    /// Reads the shapes a model sends for a string-typed tap: 7, "7", "7.0", [120, 240],
    /// "[120, 240]", "120,240", {"x": 120, "y": 240} or {"index": 7}. The tool schema declares
    /// tap as a string, so the JSON arrives as text far more often than as a number.
    private static func tapTarget(_ spec: Any) -> (number: Int?, x: Double?, y: Double?)? {
        if let value = numberValue(spec) {
            guard value.isFinite, value >= 1, value == value.rounded() else { return nil }
            return (Int(value), nil, nil)
        }
        if let text = spec as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Double(trimmed), value.isFinite, value >= 1, value == value.rounded() {
                return (Int(value), nil, nil)
            }
            let body = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]() "))
            let parts = body.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " || $0 == "\t" }).map(String.init)
            if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), a.isFinite, b.isFinite {
                return (nil, a, b)
            }
            if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") || trimmed.hasPrefix("\"") {
                if let data = trimmed.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    return tapTarget(parsed)
                }
            }
            return nil
        }
        if let array = spec as? [Any] {
            if array.count >= 2, let a = numberValue(array[0]), let b = numberValue(array[1]),
               a.isFinite, b.isFinite {
                return (nil, a, b)
            }
            if array.count == 1, let value = numberValue(array[0]), value.isFinite, value >= 1,
               value == value.rounded() {
                return (Int(value), nil, nil)
            }
            return nil
        }
        if let object = spec as? [String: Any] {
            if let raw = object["index"] ?? object["number"] ?? object["element"] ?? object["id"],
               let value = numberValue(raw), value.isFinite, value >= 1, value == value.rounded() {
                return (Int(value), nil, nil)
            }
            if let rawX = object["x"], let rawY = object["y"],
               let a = numberValue(rawX), let b = numberValue(rawY), a.isFinite, b.isFinite {
                return (nil, a, b)
            }
        }
        return nil
    }

    private static func numberValue(_ spec: Any) -> Double? {
        if let number = spec as? NSNumber { return number.doubleValue }
        if let value = spec as? Double { return value }
        if let value = spec as? Int { return Double(value) }
        if let text = spec as? String {
            return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    /// Read the [x,y] pair that look appends to each numbered line, for numbered taps.
    private static func parseLines(_ text: String) -> [(x: Double, y: Double)] {
        var result: [(x: Double, y: Double)] = []
        for line in text.split(separator: "\n") {
            guard line.contains("]"), let open = line.lastIndex(of: "["),
                  let close = line.lastIndex(of: "]"), open < close else { continue }
            let parts = String(line[line.index(after: open)..<close]).split(separator: ",")
            guard parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]) else { continue }
            result.append((x, y))
        }
        return result
    }

}



// MARK: - Gestures

extension NanoMuseHands {
    private static func keyText(_ key: String) -> String {
        ["return": "\n", "enter": "\n", "delete": "\u{8}", "backspace": "\u{8}",
         "tab": "\t", "space": " ", "escape": "\u{1b}"][key.lowercased()] ?? key
    }

}



// MARK: - Settings page

/// Settings, Hands: set up whole-phone automation in poki's order and check it.
@MainActor
struct NanoMuseHandsSettingsView: View {
    @AppStorage("nanomuse.hands.developerMode") private var developerModeAck = false
    @AppStorage("nanomuse.hands.uiAutomation") private var uiAutomationAck = false
    @StateObject private var setup = NanoMuseHandsSetupModel.shared
    @State private var summary = "Not checked yet."
    @State private var checking = false
    @State private var importingPairing = false
    @AppStorage("nanomuse.agent.switchApproval") private var switchApproval = false

    var body: some View {
        NanoMusePage(title: AppLocalized("Hands")) {
            VStack(alignment: .leading, spacing: 0) {
                NanoMuseCard {
                    NanoMuseActionRow(title: checking ? AppLocalized("Checking") : AppLocalized("Check the connection"), chevron: false) {
                        guard !checking else { return }
                        checking = true
                        Task { @MainActor in
                            setup.refreshAll()
                            summary = setup.sessionNote ?? AppLocalized("Refreshed the setup checks.")
                            checking = false
                        }
                    }
                }
                NanoMuseCaption(text: AppLocalized("Hands operates the whole iPhone, like poki: whatever app is on screen, not just nanoMuse. It uses the phone's own automation session, and each action needs the setup below."))
            }

            automationSetup

            NanoMuseCard {
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(16)
            }
            NanoMuseCaption(text: AppLocalized("Each action is sent to iOS automation on this iPhone; nothing is sent to nanoMuse Cloud."))
        }
        .onAppear { setup.activate() }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { setup.importPairing(from: url) }
        }
    }

    // MARK: Phone automation setup (the order poki uses)

    @ViewBuilder private var automationSetup: some View {
        NanoMuseCard {
            NanoMuseToggleRow(title: AppLocalized("Developer Mode is on"), isOn: $developerModeAck)
            NanoMuseRowDivider()
            NanoMuseActionRow(title: AppLocalized("Open Settings"), chevron: true) { setup.openSystemSettings() }
        }
        NanoMuseCaption(text: AppLocalized("Turn on Settings, Privacy & Security, Developer Mode, restart the iPhone, then tap Turn On. iOS shows the UI Automation switch under Settings, Developer only after Developer Mode is on."))

        NanoMuseCard {
            NanoMuseActionRow(title: AppLocalized("Check the local connection"), value: loopbackText, chevron: false) { setup.checkLoopback() }
            NanoMuseRowDivider()
            NanoMuseActionRow(title: AppLocalized("Get LocalDevVPN"), chevron: true) {
                openURL("https://apps.apple.com/search?term=LocalDevVPN")
            }
        }
        NanoMuseCaption(text: AppLocalized("Install LocalDevVPN (free) or use a proxy app that reflects 10.7.0.1 to this iPhone. Open it and tap Connect, then check the connection: it turns green when the phone's developer services answer at 10.7.0.1."))
        NanoMuseCaption(text: AppLocalized("The local connection needs Wi-Fi: iOS does not offer the phone's developer services on 10.7.0.1 over cellular, even when the VPN shows Connected. Connect to Wi-Fi, allow nanoMuse under Settings > Privacy & Security > Local Network, then check again."))

        NanoMuseCard {
            NanoMuseActionRow(title: AppLocalized("Get the Loopback shortcut"), chevron: true) {
                openURL(NanoMuseHandsShortcut.link.absoluteString)
            }
            NanoMuseRowDivider()
            NanoMuseActionRow(title: AppLocalized("Run the shortcut once"), chevron: true) {
                openURL(NanoMuseHandsShortcut.run.absoluteString)
            }
        }
        NanoMuseCaption(text: shortcutText)

        NanoMuseCard {
            if case .pin(let pin) = setup.pairing {
                Text(pin.count == 6 ? "\(pin.prefix(3)) \(pin.suffix(3))" : pin)
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                NanoMuseRowDivider()
                NanoMuseActionRow(title: AppLocalized("Open Settings"), chevron: true) { setup.openSystemSettings() }
                NanoMuseRowDivider()
                NanoMuseActionRow(title: AppLocalized("Cancel pairing"), titleColor: .red, chevron: false) { setup.cancelPairing() }
            } else {
                NanoMuseActionRow(title: AppLocalized("Pairing status"), value: pairingText, chevron: false) { setup.refreshAll() }
                if NanoMuseHandsSetupModel.supportsOnDevicePairing {
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: AppLocalized("Start pairing"), chevron: false) { setup.startPairing() }
                }
                NanoMuseRowDivider()
                NanoMuseActionRow(title: AppLocalized("Import pairing file"), chevron: true) { importingPairing = true }
                if let why = pairingFailure {
                    NanoMuseRowDivider()
                    Text(why)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        NanoMuseCaption(text: AppLocalized("On iOS 27: Start pairing, open Settings, Privacy & Security, Developer Mode, tap Pair with nanoMuse and enter the code shown here. On earlier iOS: make a pairing file on a computer (Poki Setup, pymobiledevice3, StikPair or jitterbugpair) and import it. Keep Wi-Fi on: pairing and the disk image go over the local connection."))

        NanoMuseCard {
            NanoMuseActionRow(title: AppLocalized("Developer disk image"), value: diskText, chevron: false) { setup.refreshDisk() }
            NanoMuseRowDivider()
            NanoMuseActionRow(title: diskButtonTitle, chevron: false) { setup.downloadDDI() }
        }
        NanoMuseCaption(text: AppLocalized("The image is downloaded once from the public doronz88/DeveloperDiskImage mirror and checked against its manifest. Apple signs it for this iPhone on the first mount after each restart, so this step needs internet once."))

        NanoMuseCard {
            NanoMuseToggleRow(title: AppLocalized("UI Automation is on"), isOn: $uiAutomationAck)
            NanoMuseRowDivider()
            NanoMuseActionRow(title: AppLocalized("Open Settings"), chevron: true) { setup.openSystemSettings() }
        }
        NanoMuseCaption(text: AppLocalized("Open Settings, Developer and turn on UI Automation. Without it the session opens but iOS refuses to control other apps."))

        NanoMuseCard {
            NanoMuseActionRow(title: AppLocalized("Location access"), value: locationText, chevron: false) { setup.requestLocation() }
        }
        NanoMuseCaption(text: AppLocalized("Set Location to Always so nanoMuse keeps running while you use other apps. nanoMuse does not record or send your location."))

        NanoMuseCard {
            NanoMuseToggleRow(title: AppLocalized("Ask before switching environments"), isOn: $switchApproval)
        }
        NanoMuseCaption(text: AppLocalized("When on, the agent asks you to confirm each time it switches between the Linux sandbox and the iPhone (including the first choice in a task). When off, it switches by itself, as often as the task needs."))

        NanoMuseCard {
            NanoMuseActionRow(title: AppLocalized("Start automation"), value: sessionButtonText, chevron: false) { setup.startAutomation() }
            NanoMuseRowDivider()
            NanoMuseActionRow(title: AppLocalized("End the automation session"), chevron: false) {
                setup.stopAutomation()
                summary = AppLocalized("Session ended.")
            }
        }
        if let note = setup.sessionNote {
            NanoMuseCard {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var loopbackText: String {
        switch setup.loopback {
        case .unknown: return AppLocalized("Not checked")
        case .checking: return AppLocalized("Checking")
        case .working(let ms): return AppLocalized("Connected") + " (" + String(ms) + " ms)"
        case .noAnswer: return AppLocalized("No answer")
        case .needsWiFi: return AppLocalized("Needs Wi-Fi")
        }
    }

    private var pairingText: String {
        if NanoMuseHandsFiles.hasPairingFile {
            return setup.pairingVerified ? AppLocalized("Paired") : AppLocalized("Pairing file saved")
        }
        if case .advertising = setup.pairing { return AppLocalized("Waiting for Settings") }
        return AppLocalized("Not paired")
    }

    private var pairingFailure: String? {
        if case .failed(let why) = setup.pairing { return why }
        return nil
    }

    private var shortcutText: String {
        guard let at = setup.shortcutLastAt else {
            return AppLocalized("Add the shortcut once: Get the Loopback shortcut, tap Add Shortcut, and keep Ask Before Running off. It asks the app before turning Wi-Fi off, so it can run at any time and changes nothing while the connection works.")
        }
        let when = at.formatted(date: .omitted, time: .shortened)
        return (setup.shortcutLastWorked
                ? AppLocalized("Last run") + ": " + when + " (" + AppLocalized("worked") + ")."
                : AppLocalized("Last run") + ": " + when + " (" + AppLocalized("the connection was off") + ").")
            + " " + AppLocalized("Run it once to check; it stays ready for when the local connection drops.")
    }

    private var diskText: String {
        switch setup.disk {
        case .checking: return AppLocalized("Checking")
        case .missing: return AppLocalized("Not downloaded")
        case .downloading(let step): return step
        case .downloaded: return AppLocalized("Downloaded")
        case .ready: return AppLocalized("Ready")
        case .failed: return AppLocalized("Download failed")
        }
    }

    private var diskButtonTitle: String {
        switch setup.disk {
        case .downloading: return AppLocalized("Downloading")
        case .downloaded, .ready: return AppLocalized("Check the disk image again")
        default: return AppLocalized("Download the developer disk image")
        }
    }

    private var locationText: String {
        switch setup.locationStatus {
        case .authorizedAlways: return AppLocalized("Always")
        case .authorizedWhenInUse: return AppLocalized("While Using")
        case .denied, .restricted: return AppLocalized("Off")
        case .notDetermined: return AppLocalized("Allow")
        @unknown default: return AppLocalized("Allow")
        }
    }

    private var sessionButtonText: String {
        switch setup.session {
        case .idle: return AppLocalized("Not started")
        case .preparing(let step): return step
        case .ready: return AppLocalized("Ready")
        case .needsAttention: return AppLocalized("Needs attention")
        }
    }

    private func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(text)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func openURL(_ string: String) {
        if let url = URL(string: string) {
            UIApplication.shared.open(url)
        }
    }
}

