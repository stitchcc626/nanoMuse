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
        // steps (a JSON array, as text or array) runs a sequence in this one call; otherwise
        // this object is the one step. Every call returns the screen after its actions.
        let list: [[String: Any]]
        if let raw = object["steps"] {
            var parsed = raw as? [[String: Any]]
            if parsed == nil, let text = raw as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let bytes = trimmed.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: bytes) {
                    parsed = json as? [[String: Any]]
                }
            }
            guard let steps = parsed, !steps.isEmpty else {
                return "Hands action failed: steps must be a non-empty JSON array of action objects, for example '[{\"tap\":\"7\"},{\"type\":\"hello\"}]'."
            }
            list = steps
        } else {
            list = [object]
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: list),
              let json = String(data: encoded, encoding: .utf8) else {
            return "Hands action failed: the steps could not be read."
        }
        return await NanoMuseHandsWorker.run {
            NanoMuseHands.runSteps(stepsJson: json)
        }
    }

    /// Runs all steps of one hands_do call on the large-stack worker thread, settles after
    /// every acting step and returns the summary plus the resulting screen, so the model acts
    /// from that screen directly instead of spending a round trip on hands_look.
    private static func runSteps(stepsJson: String) -> String {
        guard let data = stepsJson.data(using: .utf8),
              let steps = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              !steps.isEmpty else {
            return "Hands action failed: the step list is empty or not valid JSON."
        }
        let initial = NanoMuseInProcessHands.readElements()
        guard var current = initial.elements else {
            return "Hands action failed: " + (initial.error ?? "the automation session could not read the screen.")
        }
        let baseline = NanoMuseInProcessHands.fingerprint(current)
        var performed: [String] = []
        var failure: String? = nil
        var failureStep: Int? = nil
        var sawAction = false

        /// Reads the screen after an action until it stops changing (pokis post-action
        /// observation): the next step and the model both see the settled result.
        func settle(long: Bool) {
            let before = NanoMuseInProcessHands.fingerprint(current)
            let result = NanoMuseInProcessHands.settled(before: before,
                changeTimeout: long ? 2.0 : 0.9, settleTimeout: long ? 1.2 : 0.6)
            if let elements = result.elements { current = elements }
        }
        /// Reads the screen now and resolves a number, point or text to coordinates.
        func aim(_ spec: Any, _ action: String) -> (point: (x: Double, y: Double)?, error: String?) {
            let read = NanoMuseInProcessHands.readElements()
            guard let elements = read.elements else {
                return (nil, read.error ?? "the screen could not be read")
            }
            current = elements
            return targetPoint(spec, action: action, on: elements)
        }

        for (index, step) in steps.enumerated() {
            let marker = steps.count > 1 ? "[" + String(index + 1) + "/" + String(steps.count) + "] " : ""
            var details: [String] = []
            var stepError: String? = nil

            func take(_ outcome: String, long: Bool) {
                if outcome.hasPrefix("Hands action failed") { stepError = outcome; return }
                details.append(outcome)
                sawAction = true
                settle(long: long)
            }

            if let tap = step["tap"] {
                let resolved = aim(tap, "tap")
                if let why = resolved.error { stepError = why }
                else if let point = resolved.point {
                    take(NanoMuseInProcessHands.tap(point.x, point.y), long: false)
                }
            }
            if stepError == nil, let hold = step["longpress"] {
                let resolved = aim(hold, "longpress")
                if let why = resolved.error { stepError = why }
                else if let point = resolved.point {
                    take(NanoMuseInProcessHands.longPress(point.x, point.y), long: true)
                }
            }
            if stepError == nil, let double = step["doubletap"] {
                let resolved = aim(double, "doubletap")
                if let why = resolved.error { stepError = why }
                else if let point = resolved.point {
                    take(NanoMuseInProcessHands.doubleTap(point.x, point.y), long: false)
                }
            }
            if stepError == nil, let text = step["type"] as? String {
                take(NanoMuseInProcessHands.type(text), long: false)
            }
            if stepError == nil, let key = step["key"] as? String {
                take(NanoMuseInProcessHands.type(keyText(key)), long: false)
            }
            if stepError == nil, let swipe = step["swipe"] {
                take(NanoMuseInProcessHands.swipe(swipeDirection(swipe)), long: true)
            }
            if stepError == nil, let launch = step["launch"] as? String {
                take(NanoMuseInProcessHands.launch(launch), long: true)
            }
            if stepError == nil, let button = step["button"] as? String {
                take(NanoMuseInProcessHands.press(button), long: true)
            }
            if stepError == nil, let rawWait = step["wait"], let wait = numberValue(rawWait), wait.isFinite {
                let ms = max(0, min(Int(wait.rounded()), 10_000))
                if ms > 0 { Thread.sleep(forTimeInterval: Double(ms) / 1000.0) }
                details.append("waited " + String(ms) + " ms")
            }
            if let why = stepError {
                failure = why
                failureStep = index + 1
                break
            }
            if details.isEmpty {
                failure = "Hands action failed: step " + String(index + 1) + " has no action. Use tap, longpress, doubletap, type, key, swipe, launch, button or wait."
                failureStep = index + 1
                break
            }
            performed.append(marker + details.joined(separator: "; "))
        }

        var lines: [String] = []
        if let why = failure {
            lines.append(why.hasPrefix("Hands action failed") ? why : "Hands action failed: " + why)
            if !performed.isEmpty { lines.append("Steps that ran: " + performed.joined(separator: " -> ")) }
            if let number = failureStep { lines.append("Stopped at step " + String(number) + " of " + String(steps.count) + ".") }
            if let after = NanoMuseInProcessHands.readElements().elements { current = after }
        } else {
            lines.append("Hands did: " + performed.joined(separator: " -> "))
            if sawAction, NanoMuseInProcessHands.fingerprint(current) == baseline {
                lines.append("No visible change on screen after these actions; check the target or the app's response.")
            }
            lines.append("Act from this screen directly; call hands_look only when you need a fresh read.")
        }
        lines.append(NanoMuseInProcessHands.format(current))
        return lines.joined(separator: "\n")
    }

    private static func swipeDirection(_ spec: Any) -> String {
        if let text = spec as? String { return text }
        if let object = spec as? [String: Any] {
            return object["direction"] as? String ?? object["in"] as? String ?? "up"
        }
        return "up"
    }

    /// Resolves one target of tap/longpress/doubletap to screen coordinates: an element number
    /// (as a model sends it, number or text), an [x, y] point, an object with x/y or index,
    /// or a text to find on the screen (exactly one element whose label, value or identifier
    /// matches, else the one substring match). Returns the sentence to give the model on error.
    private static func targetPoint(_ spec: Any, action: String, on elements: [NanoMuseHands.Element]) -> (point: (x: Double, y: Double)?, error: String?) {
        if let target = tapTarget(spec) {
            if let number = target.number {
                guard number <= elements.count else {
                    return (nil, "Hands action failed: no element numbered " + String(number) + "; read the screen again (hands_look) and use a number from it.")
                }
                let element = elements[number - 1]
                return ((element.centreX, element.centreY), nil)
            }
            guard let x = target.x, let y = target.y else {
                return (nil, "Hands action failed: " + action + " needs a valid point.")
            }
            return ((x, y), nil)
        }
        let query: String
        if let text = spec as? String {
            query = text
        } else if let object = spec as? [String: Any],
                  let label = (object["label"] ?? object["text"] ?? object["name"]) as? String {
            query = label
        } else {
            return (nil, "Hands action failed: " + action + " needs an element number from hands_look (for example \"7\"), an [x, y] point (for example \"[120, 240]\") or the element's text (for example \"Copy\"); got " + String(describing: spec) + ".")
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "Hands action failed: " + action + " needs a non-empty text to find.")
        }
        let shown = Array(elements.prefix(maxElements))
        let lowered = trimmed.lowercased()
        func words(_ element: NanoMuseHands.Element) -> [String] {
            [element.label, element.value, element.identifier]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        }
        let exact = shown.enumerated().filter { pair in words(pair.element).contains(lowered) }
        let partial = shown.enumerated().filter { pair in words(pair.element).contains { $0.contains(lowered) } }
        let hits = exact.isEmpty ? partial : exact
        guard !hits.isEmpty else {
            return (nil, "Hands action failed: nothing on screen matches \"" + trimmed + "\". Check the screen (hands_look) or use an element number.")
        }
        guard hits.count == 1 else {
            let choices = hits.prefix(6).map { String($0.offset + 1) + ": " + $0.element.text }.joined(separator: " | ")
            return (nil, "Hands action failed: \"" + trimmed + "\" matches " + String(hits.count) + " elements (" + choices + "). Use the element number instead.")
        }
        let hit = hits[0]
        return ((hit.element.centreX, hit.element.centreY), nil)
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

