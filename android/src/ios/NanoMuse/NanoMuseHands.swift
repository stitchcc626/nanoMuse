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

enum NanoMuseHands {
    /// Runner base URL, without a trailing slash. Overridable in Settings.
    static let endpointKey = "nanomuse.hands.endpoint"
    static let defaultEndpoint = "http://127.0.0.1:8100"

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

/// Settings, Hands: the runner address, a connectivity check, and what an owner has to switch on.
@MainActor
struct NanoMuseHandsSettingsView: View {
    @AppStorage(NanoMuseHands.endpointKey) private var endpoint = NanoMuseHands.defaultEndpoint
    @State private var summary = "Not checked yet."
    @State private var checking = false

    var body: some View {
        NanoMusePage(title: AppLocalized("Hands")) {
            VStack(alignment: .leading, spacing: 0) {
                NanoMuseCard {
                    NanoMuseRowLabel(title: AppLocalized("Runner address"), value: endpoint, chevron: false)
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: checking ? AppLocalized("Checking") : AppLocalized("Check the connection"), chevron: false) {
                        guard !checking else { return }
                        checking = true
                        let saved = endpoint
                        Task { @MainActor in
                            NanoMuseHands.setEndpoint(saved)
                            summary = await NanoMuseHands.probe()
                            checking = false
                        }
                    }
                }
                NanoMuseCaption(text: AppLocalized("Enter the address of WebDriverAgent on this phone, usually http://127.0.0.1:8100 with a loopback tunnel. Developer Mode and Automation Mode must be on, and the runner must be trusted."))
            }
            NanoMuseCard {
                TextField(AppLocalized("Runner address"), text: $endpoint)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))
                    .padding(16)
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
            NanoMuseCaption(text: AppLocalized("Then tell the agent to look at the screen and tap or type. Each action goes to the runner on this phone; nothing is sent to nanoMuse Cloud."))
        }
    }
}
