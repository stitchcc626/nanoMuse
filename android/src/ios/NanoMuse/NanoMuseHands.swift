//
//  NanoMuseHands.swift
//  nanoMuse
//
//  Hands on iPhone: operating the foreground app through a WebDriverAgent runner, the transport
//  poki uses (JosssphZhou/poki, AGPL-3.0, docs/ios-core.md). The runner is a separately trusted
//  test runner on this device; no injection into other apps and no private API. Developer Mode and
//  Automation Mode, plus a loopback tunnel to the runner, are the owner's setup.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum NanoMuseHands {
    /// Runner base URL, without a trailing slash. Overridable in Settings.
    static let endpointKey = "nanomuse.hands.endpoint"
    static let defaultEndpoint = "http://127.0.0.1:8100"
    /// Which automation path carries hands actions: "runner" or "in-process" (poki's default).
    static let pathKey = "nanomuse.hands.path"
    static let defaultPath = "runner"

    static var path: String {
        let saved = UserDefaults.standard.string(forKey: pathKey)?.lowercased()
        return saved == "in-process" ? "in-process" : "runner"
    }

    static func setPath(_ value: String) {
        UserDefaults.standard.set(value, forKey: pathKey)
    }

    static var endpoint: String {
        let saved = UserDefaults.standard.string(forKey: endpointKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false ? saved : defaultEndpoint) ?? defaultEndpoint
    }

    static func setEndpoint(_ value: String) {
        UserDefaults.standard.set(value, forKey: endpointKey)
    }

    /// How many elements hands_look lists at most, so a crowded screen cannot fill the context.
    static let maxElements = 120

    struct HandsError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    // MARK: - Transport

    /// One WDA HTTP exchange. A stale session is recreated and the request retried once.
    static func request(_ method: String, _ path: String, body: Data? = nil,
                        retry: Bool = true) async throws -> Data {
        guard let url = URL(string: endpoint + path) else {
            throw HandsError(message: "Invalid runner address: " + endpoint)
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = 15
        if let body {
            urlRequest.httpBody = body
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404, retry, path.hasPrefix("/session/") {
                try await ensureSession(force: true)
                return try await request(method, path, body: body, retry: false)
            }
            guard (200..<300).contains(status) else {
                let detail = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
                throw HandsError(message: "Runner returned " + String(status) + ": " + String(detail))
            }
            return data
        } catch let error as HandsError {
            throw error
        } catch {
            throw HandsError(message: "Runner unreachable at " + endpoint + ": " + error.localizedDescription
                + ". Check Developer Mode, Automation Mode and the tunnel.")
        }
    }

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    /// Keep one session open, reopen it on a failed read. The same shape poki uses.
    static func ensureSession(force: Bool = false) async throws {
        if !force, let id = UserDefaults.standard.string(forKey: "nanomuse.hands.session"), !id.isEmpty {
            return
        }
        let capabilities: [String: Any] = ["alwaysMatch": [
            "bundleId": "com.apple.springboard",
            "automationName": "XCTest",
            "platformName": "iOS",
        ]]
        let data = try await request("POST", "/session", body: try json(["capabilities": capabilities]), retry: false)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HandsError(message: "Runner did not return a session id. Is WebDriverAgent running?")
        }
        let value = object["value"] as? [String: Any]
        guard let session = value?["sessionId"] as? String ?? object["sessionId"] as? String else {
            throw HandsError(message: "Runner did not return a session id. Is WebDriverAgent running?")
        }
        UserDefaults.standard.set(session, forKey: "nanomuse.hands.session")
    }

    static func sessionPath(_ path: String) async throws -> String {
        try await ensureSession()
        let id = UserDefaults.standard.string(forKey: "nanomuse.hands.session") ?? ""
        return "/session/" + id + path
    }

    static func closeSession() async {
        guard let id = UserDefaults.standard.string(forKey: "nanomuse.hands.session"), !id.isEmpty else { return }
        _ = try? await request("DELETE", "/session/" + id, retry: false)
        UserDefaults.standard.removeObject(forKey: "nanomuse.hands.session")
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

    /// WDA's JSON source -> flat list. The application root has no frame and no text, so it is
    /// skipped exactly as in poki's flatten().
    static func flatten(_ node: [String: Any], depth: Int = 0, into result: inout [Element]) {
        let rect = node["rect"] as? [String: Any]
        let x = rect?["x"] as? Double ?? (rect?["x"] as? Int).map(Double.init) ?? 0
        let y = rect?["y"] as? Double ?? (rect?["y"] as? Int).map(Double.init) ?? 0
        let w = rect?["width"] as? Double ?? (rect?["width"] as? Int).map(Double.init) ?? 0
        let h = rect?["height"] as? Double ?? (rect?["height"] as? Int).map(Double.init) ?? 0
        let visible = node["isVisible"] as? Bool ?? true
        if depth > 0, visible, w > 0, h > 0 {
            var element = Element()
            element.type = node["type"] as? String ?? "Other"
            element.label = text(of: node["label"]) ?? text(of: node["name"]) ?? ""
            element.value = text(of: node["value"]) ?? ""
            element.identifier = text(of: node["name"]) ?? ""
            element.frameX = x
            element.frameY = y
            element.frameW = w
            element.frameH = h
            element.depth = depth
            let enabledRaw = node["isEnabled"] ?? node["enabled"]
            element.enabled = (enabledRaw as? Bool ?? true)
                && !["false", "0"].contains(text(of: enabledRaw)?.lowercased() ?? "")
            element.selected = node["isSelected"] as? Bool ?? node["selected"] as? Bool ?? false
            if !element.text.isEmpty { result.append(element) }
        }
        for child in node["children"] as? [[String: Any]] ?? [] {
            flatten(child, depth: depth + 1, into: &result)
        }
    }

    private static func text(of value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return string(of: number) }
        return nil
    }

    private static func string(of number: NSNumber) -> String {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        return number.stringValue
    }

    // MARK: - Agent tools

    /// One entry for both paths, so the tools and the prompt do not need to know which one
    /// the owner set up. The in-process path blocks, so hop off the main actor.
    static func lookAny() async -> String {
        if path == "in-process" {
            return await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.look()
            }.value
        }
        return await look()
    }

    static func doAny(_ arguments: String) async -> String {
        if path == "in-process" {
            return await doInProcess(arguments)
        }
        return await doAction(arguments)
    }

    private static func doInProcess(_ arguments: String) async -> String {
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Hands: arguments must be a JSON object."
        }
        let tree = await Task.detached(priority: .userInitiated) {
            NanoMuseInProcessHands.look()
        }.value
        let elements = parseLines(tree)
        var actions: [String] = []
        if let tap = object["tap"] {
            var x = 0.0, y = 0.0
            if let number = tap as? Int, number >= 1, number <= elements.count {
                x = elements[number - 1].x
                y = elements[number - 1].y
            } else if let array = tap as? [Any], array.count >= 2,
                      let a = array[0] as? Double ?? (array[0] as? Int).map(Double.init),
                      let b = array[1] as? Double ?? (array[1] as? Int).map(Double.init) {
                x = a; y = b
            } else {
                return "Hands: tap needs a number from hands_look or [x, y]."
            }
            actions.append(await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.tap(x, y)
            }.value)
        }
        if let text = object["type"] as? String {
            let value = text
            actions.append(await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.type(value)
            }.value)
        }
        if let key = object["key"] as? String {
            let value = keyText(key)
            actions.append(await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.type(value)
            }.value)
        }
        if let launch = object["launch"] as? String {
            let value = launch
            actions.append(await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.launch(value)
            }.value)
        }
        if let button = object["button"] as? String {
            let value = button
            actions.append(await Task.detached(priority: .userInitiated) {
                NanoMuseInProcessHands.press(value)
            }.value)
        }
        guard !actions.isEmpty else {
            return "Hands: no action given. Use tap, type, key, launch, button or wait."
        }
        return "Hands did: " + actions.joined(separator: "; ") + ". Call hands_look to see the result."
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

    static func look() async -> String {
        do {
            try await ensureSession()
            let path = try await sessionPath("/source?format=json")
            let data = try await request("GET", path)
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "Hands: the runner returned a source that is not JSON."
            }
            var elements: [Element] = []
            flatten(root, into: &elements)
            let shown = Array(elements.prefix(maxElements))
            var lines: [String] = []
            for (index, element) in shown.enumerated() {
                lines.append("\(index + 1). " + element.line)
            }
            let header = "Foreground screen, " + String(elements.count) + " element(s)"
                + (elements.count > shown.count ? ", showing the first " + String(shown.count) + "." : ".")
            return header + "\n" + lines.joined(separator: "\n")
                + "\nTap by number with hands_do(tap: n), or give [x, y]. Coordinates are points in the screen."
        } catch {
            return "Hands look failed: " + ((error as? HandsError)?.message ?? error.localizedDescription)
        }
    }

    static func doAction(_ arguments: String) async -> String {
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Hands: arguments must be a JSON object."
        }
        do {
            let session = try await sessionPath("")
            var actions: [String] = []
            if let tap = object["tap"] {
                actions.append(try await tapAction(tap, session: session))
            }
            if let type = object["type"] as? String {
                actions.append(try await sendKeys(type, session: session))
            }
            if let key = object["key"] as? String {
                actions.append(try await sendKeys(keyText(key), session: session))
            }
            if let swipe = object["swipe"] {
                actions.append(try await swipeAction(swipe, session: session))
            }
            if let launch = object["launch"] as? String {
                _ = try await request("POST", session + "/wda/apps/launch", body: try json(["bundleId": launch]))
                actions.append("launched " + launch)
            }
            if let button = object["button"] as? String {
                let endpoint = ["home": "home", "lock": "lock", "volume_up": "volumeUp",
                                "volume_down": "volumeDown"][button] ?? button
                _ = try await request("POST", session + "/wda/button/press", body: try json(["name": endpoint]))
                actions.append("pressed " + button)
            }
            if let wait = object["wait"] as? Int {
                try await Task.sleep(nanoseconds: UInt64(max(0, min(wait, 10_000))) * 1_000_000)
                actions.append("waited " + String(wait) + " ms")
            }
            guard !actions.isEmpty else {
                return "Hands: no action given. Use tap, type, key, swipe, launch, button or wait."
            }
            return "Hands did: " + actions.joined(separator: "; ") + ". Call hands_look to see the result."
        } catch {
            return "Hands action failed: " + ((error as? HandsError)?.message ?? error.localizedDescription)
        }
    }
}


// MARK: - Gestures

extension NanoMuseHands {
    private static func keyText(_ key: String) -> String {
        ["return": "\n", "enter": "\n", "delete": "\u{8}", "backspace": "\u{8}",
         "tab": "\t", "space": " ", "escape": "\u{1b}"][key.lowercased()] ?? key
    }

    /// A tap target is either a number from hands_look or an [x, y] point. Numbered targets are
    /// resolved from a fresh tree so a tap does not use coordinates from an old screen.
    private static func tapAction(_ spec: Any, session: String) async throws -> String {
        var x: Double
        var y: Double
        if let number = spec as? Int {
            let elements = try await currentElements(session: session)
            guard number >= 1, number <= elements.count else {
                throw HandsError(message: "No element numbered " + String(number) + "; call hands_look first.")
            }
            let element = elements[number - 1]
            x = element.centreX
            y = element.centreY
        } else if let array = spec as? [Any], array.count >= 2,
                  let a = array[0] as? Double ?? (array[0] as? Int).map(Double.init),
                  let b = array[1] as? Double ?? (array[1] as? Int).map(Double.init) {
            x = a
            y = b
        } else {
            throw HandsError(message: "tap needs a number from hands_look or [x, y].")
        }
        _ = try await request("POST", session + "/wda/tap/0", body: try json(["x": x, "y": y]))
        return "tapped [" + String(Int(x)) + "," + String(Int(y)) + "]"
    }

    private static func sendKeys(_ text: String, session: String) async throws -> String {
        _ = try await request("POST", session + "/wda/keys", body: try json(["keys": Array(text)]))
        return "typed " + String(text.count) + " character(s)"
    }

    private static func swipeAction(_ spec: Any, session: String) async throws -> String {
        let direction: String
        if let text = spec as? String {
            direction = text
        } else if let object = spec as? [String: Any] {
            direction = object["direction"] as? String ?? object["in"] as? String ?? "up"
        } else {
            direction = "up"
        }
        let size = try await screenSize(session: session)
        let cx = size.width / 2
        let cy = size.height / 2
        let distance = min(size.width, size.height) * 0.3
        let fromX: Double, fromY: Double, toX: Double, toY: Double
        switch direction.lowercased() {
        case "down": (fromX, fromY, toX, toY) = (cx, cy - distance, cx, cy + distance)
        case "left": (fromX, fromY, toX, toY) = (cx + distance, cy, cx - distance, cy)
        case "right": (fromX, fromY, toX, toY) = (cx - distance, cy, cx + distance, cy)
        default:     (fromX, fromY, toX, toY) = (cx, cy + distance, cx, cy - distance)
        }
        _ = try await request("POST", session + "/wda/dragfromtoforduration", body: try json([
            "fromX": fromX, "fromY": fromY, "toX": toX, "toY": toY, "duration": 0.4,
        ]))
        return "swiped " + direction
    }

    private static func currentElements(session: String) async throws -> [Element] {
        let data = try await request("GET", session + "/source?format=json")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HandsError(message: "The runner returned a tree that is not JSON.")
        }
        var elements: [Element] = []
        flatten(root, into: &elements)
        return elements
    }

    private static func screenSize(session: String) async throws -> (width: Double, height: Double) {
        let data = try await request("GET", session + "/window/size")
        // WDA reports points in its own coordinate space; fall back to a common logical
        // size without touching UIScreen.main, which is main-actor isolated.
        let fallback = (width: 390.0, height: 844.0)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fallback
        }
        let value = object["value"] as? [String: Any] ?? object
        let width = value["width"] as? Double ?? (value["width"] as? Int).map(Double.init) ?? fallback.width
        let height = value["height"] as? Double ?? (value["height"] as? Int).map(Double.init) ?? fallback.height
        return (width, height)
    }

    // MARK: - Connectivity check

    static func probe() async -> String {
        do {
            try await ensureSession(force: true)
            let elements = try await currentElements(session: try await sessionPath(""))
            let result = "Runner connected at " + endpoint + ". " + String(elements.count) + " element(s) in the foreground app."
            await closeSession()
            return result
        } catch {
            return "Runner not reachable: " + ((error as? HandsError)?.message ?? error.localizedDescription)
        }
    }
}


// MARK: - Settings page

/// Settings, Hands: pick the automation path, read what each one needs, check it, and go.
@MainActor
struct NanoMuseHandsSettingsView: View {
    @AppStorage(NanoMuseHands.pathKey) private var path = NanoMuseHands.defaultPath
    @AppStorage(NanoMuseHands.endpointKey) private var endpoint = NanoMuseHands.defaultEndpoint
    @AppStorage("nanomuse.hands.developerMode") private var developerModeAck = false
    @AppStorage("nanomuse.hands.uiAutomation") private var uiAutomationAck = false
    @StateObject private var setup = NanoMuseHandsSetupModel.shared
    @State private var summary = "Not checked yet."
    @State private var checking = false
    @State private var importingPairing = false

    private var isInProcess: Bool { path == "in-process" }

    var body: some View {
        NanoMusePage(title: AppLocalized("Hands")) {
            VStack(alignment: .leading, spacing: 0) {
                NanoMuseCard {
                    Picker(AppLocalized("Automation path"), selection: $path) {
                        Text(AppLocalized("Runner on this phone")).tag("runner")
                        Text(AppLocalized("In this app")).tag("in-process")
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: checking ? AppLocalized("Checking") : AppLocalized("Check the connection"), chevron: false) {
                        guard !checking else { return }
                        checking = true
                        let chosen = path
                        let address = endpoint
                        Task { @MainActor in
                            NanoMuseHands.setPath(chosen)
                            NanoMuseHands.setEndpoint(address)
                            if chosen == "in-process" {
                                setup.refreshAll()
                                summary = setup.sessionNote ?? AppLocalized("Refreshed the setup checks.")
                            } else {
                                summary = await NanoMuseHands.probe()
                            }
                            checking = false
                        }
                    }
                }
                NanoMuseCaption(text: AppLocalized("The runner path needs a WebDriverAgent runner and a tunnel. The in-app path runs the automation inside nanoMuse, like poki: local connection, pairing, developer disk image and UI Automation. Both use the same hands_look and hands_do tools."))
            }

            if isInProcess {
                inProcessSetup
            } else {
                NanoMuseCard {
                    step("1", AppLocalized("Install a WebDriverAgent runner on this phone with Poki Setup, and trust its certificate in Settings, General, VPN & Device Management."))
                    NanoMuseRowDivider()
                    step("2", AppLocalized("Turn on Developer Mode in Settings, Privacy & Security, then allow Automation Mode when iOS asks."))
                    NanoMuseRowDivider()
                    step("3", AppLocalized("Set up a loopback tunnel so 127.0.0.1:8100 reaches the runner, as the poki guide describes."))
                    NanoMuseRowDivider()
                    step("4", AppLocalized("Enter the runner address below and tap Check the connection."))
                }
                NanoMuseCard {
                    TextField(AppLocalized("Runner address"), text: $endpoint)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 13, design: .monospaced))
                        .padding(16)
                }
            }

            NanoMuseCard {
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(16)
            }
            NanoMuseCaption(text: AppLocalized("Each action goes to the runner or the on-device automation session; nothing is sent to nanoMuse Cloud."))
        }
        .onAppear { if isInProcess { setup.activate() } }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { setup.importPairing(from: url) }
        }
    }

    // MARK: In-app automation setup (the order poki uses)

    @ViewBuilder private var inProcessSetup: some View {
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

