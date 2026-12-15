//
//  NanoMuseInProcessHands.swift
//  nanoMuse
//
//  Hands' automation engine, ported from poki (JosssphZhou/poki's Native/InProcess.m, AGPL-3.0).
//  PKInProcess opens the testmanagerd session, turns on Automation Mode, reads the front app's
//  accessibility tree and synthesizes touches and text: it operates the whole phone, whichever
//  app is on screen, not only nanoMuse. It needs the developer disk image mounted, pairing and
//  the local connection; all of it is checked and explained in Settings, Hands.
//

import Foundation
import UIKit

/// The phone automation engine. Every call blocks in PKInProcess, so all work runs off the
/// main thread on this serial queue.
private let inProcessQueue = DispatchQueue(label: "nanomuse.hands.inprocess", qos: .userInitiated)

enum NanoMuseInProcessHands {
    enum PathStatus: Equatable {
        case unavailable(String)
        case ready
        case needsAttention(String)

        var text: String {
            switch self {
            case .unavailable(let why): return "Unavailable: " + why
            case .ready: return "Ready"
            case .needsAttention(let why): return "Needs attention: " + why
            }
        }
    }

    /// Developer frameworks load only while a developer disk image is mounted on the phone.
    static func frameworksAvailable() -> Bool {
        inProcessQueue.sync { PKInProcess.shared().developerFrameworksAvailable() }
    }

    /// Open the daemon session and Automation Mode. iOS may ask the owner to authenticate; this
    /// blocks until that happens, so it must run on the worker queue.
    static func prepare() -> [String: Any] {
        inProcessQueue.sync { PKInProcess.shared().prepare() }
    }

    static func close() {
        inProcessQueue.sync { _ = PKInProcess.shared().close() }
    }

    static func status() -> PathStatus {
        guard frameworksAvailable() else {
            return .unavailable("the developer disk image is not mounted yet. In Hands, set up the local connection, pair this iPhone and tap Start Automation so nanoMuse mounts it.")
        }
        let result = prepare()
        guard result["ok"] as? Bool == true else {
            let detail = result["detail"] as? String ?? result["code"] as? String ?? "unknown error"
            return .needsAttention(detail)
        }
        return .ready
    }

    // MARK: - Read

    /// The foreground app's elements, or nil with the reason in `error`.
    static func readElements() -> (elements: [NanoMuseHands.Element]?, error: String?) {
        var code: NSString? = nil
        guard let xml = inProcessQueue.sync(execute: { () -> String? in
            let prepared = PKInProcess.shared().prepare()
            if prepared["ok"] as? Bool != true {
                let detail = prepared["detail"] as? String ?? (prepared["code"] as? String ?? "the session did not open")
                code = detail as NSString
                return nil
            }
            return PKInProcess.shared().sourceXML(nil, code: &code)
        }) else {
            return (nil, code as String? ?? "the automation session could not read the screen. Check UI Automation and Automation Mode.")
        }
        return (parse(xml), nil)
    }

    /// The screen as the model reads it: a numbered list with frames.
    static func format(_ elements: [NanoMuseHands.Element]) -> String {
        let shown = Array(elements.prefix(NanoMuseHands.maxElements))
        var lines: [String] = []
        for (index, element) in shown.enumerated() {
            lines.append(String(index + 1) + ". " + element.line)
        }
        let header = "Foreground screen, " + String(elements.count) + " element(s)"
            + (elements.count > shown.count ? ", showing the first " + String(shown.count) + "." : ".")
        return header + "\n" + lines.joined(separator: "\n")
            + "\nTap by number with hands_do(tap: n), or give [x, y]. Coordinates are points in the screen."
    }

    /// The front app's tree in WebDriverAgent source format, flattened by NanoMuseHands the same
    /// way as the runner path, so the model sees one list whichever path is chosen.
    static func look() -> String {
        let result = readElements()
        if let elements = result.elements { return format(elements) }
        return "Hands look failed: " + (result.error ?? "the automation session could not read the screen. Check UI Automation and Automation Mode.")
    }

    /// A fingerprint of what the screen shows, to tell whether an action changed it.
    static func fingerprint(_ elements: [NanoMuseHands.Element]) -> String {
        elements.prefix(NanoMuseHands.maxElements).map { element in
            [element.type, element.label, element.value, element.identifier,
             String(Int(element.frameX.rounded())), String(Int(element.frameY.rounded())),
             String(Int(element.frameW.rounded())), String(Int(element.frameH.rounded())),
             element.enabled ? "1" : "0", element.selected ? "1" : "0"].joined(separator: "|")
        }.joined(separator: "\n")
    }

    /// Reads the screen after an action once the user interface has stopped changing: waits
    /// for the elements to differ from `before` (when given), then for two equal reads a
    /// short moment apart. Never blocks longer than changeTimeout + settleTimeout.
    static func settled(before: String?, changeTimeout: TimeInterval = 0.9, settleTimeout: TimeInterval = 0.6) -> (elements: [NanoMuseHands.Element]?, error: String?) {
        let started = Date()
        var last: [NanoMuseHands.Element]? = nil
        var lastFingerprint: String? = nil
        var stableSince: Date? = nil
        Thread.sleep(forTimeInterval: 0.1)
        while true {
            let result = readElements()
            guard let elements = result.elements else { return (last, result.error) }
            let fingerprint = fingerprint(elements)
            let now = Date()
            if before == nil || fingerprint != before {
                if fingerprint == lastFingerprint {
                    if stableSince == nil { stableSince = now }
                    if now.timeIntervalSince(stableSince ?? now) >= 0.14 { return (elements, nil) }
                } else {
                    lastFingerprint = fingerprint
                    stableSince = now
                }
            }
            last = elements
            if now.timeIntervalSince(started) >= changeTimeout + settleTimeout { return (last, nil) }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// WDA's XML uses <XCUIElementTypeButton label="..." value="..." x="..." .../>.
    /// Parsed by hand so no XML parser needs to be added to the target.
    private static func parse(_ xml: String) -> [NanoMuseHands.Element] {
        var elements: [NanoMuseHands.Element] = []
        var position = xml.startIndex
        while position < xml.endIndex {
            guard let start = xml.range(of: "<XCUIElementType", range: position..<xml.endIndex) else { break }
            let tagStart = xml.index(start.lowerBound, offsetBy: "<XCUIElementType".count)
            let tagEnd = xml[tagStart...].firstIndex(of: " ") ?? xml[tagStart...].firstIndex(of: ">") ?? xml.endIndex
            let tag = String(xml[tagStart..<tagEnd])
            guard let tagClose = xml[tagEnd...].firstIndex(of: ">") else { break }
            let attributesText = String(xml[tagStart..<tagClose])
            var attributes: [String: String] = [:]
            var cursor = attributesText.startIndex
            while cursor < attributesText.endIndex {
                guard let equal = attributesText[cursor...].firstIndex(of: "=") else { break }
                let key = String(attributesText[cursor..<equal])
                    .trimmingCharacters(in: .whitespaces)
                let quoteStart = attributesText.index(after: equal)
                guard quoteStart < attributesText.endIndex,
                      attributesText[quoteStart] == "\"" else { break }
                let valueStart = attributesText.index(after: quoteStart)
                guard let valueEnd = attributesText[valueStart...].firstIndex(of: "\"") else { break }
                attributes[key] = String(attributesText[valueStart..<valueEnd])
                cursor = attributesText.index(after: valueEnd)
            }
            var element = NanoMuseHands.Element()
            element.type = tag
            element.label = attributes["label"] ?? ""
            element.value = attributes["value"] ?? ""
            element.identifier = attributes["name"] ?? attributes["identifier"] ?? ""
            element.frameX = Double(attributes["x"] ?? "") ?? 0
            element.frameY = Double(attributes["y"] ?? "") ?? 0
            element.frameW = Double(attributes["width"] ?? "") ?? 0
            element.frameH = Double(attributes["height"] ?? "") ?? 0
            element.enabled = attributes["enabled"] != "false"
            element.selected = attributes["selected"] == "true"
            if element.frameW > 0, element.frameH > 0, !element.text.isEmpty {
                elements.append(element)
            }
            position = xml.index(after: tagClose)
        }
        return elements
    }

    // MARK: - Act

    static func tap(_ x: Double, _ y: Double) -> String {
        let point = PKTouchPoint.at(CGPoint(x: x, y: y), offset: 0)
        let outcome = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().touch([[point]], timeout: 10)
        }
        return outcome.delivery == .sent
            ? "tapped [" + String(Int(x)) + "," + String(Int(y)) + "]"
            : "Hands action failed: tap may not have reached the app: " + (outcome.code ?? "no reply")
    }

    /// Press and hold at a point for about a second: opens the press-and-hold menu (text
    /// selection: Select All, Copy; app context menus).
    static func longPress(_ x: Double, _ y: Double, hold: Double = 1.0) -> String {
        let start = PKTouchPoint.at(CGPoint(x: x, y: y), offset: 0)
        let end = PKTouchPoint.at(CGPoint(x: x, y: y), offset: max(0.3, min(hold, 3.0)))
        let outcome = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().touch([[start, end]], timeout: 10)
        }
        return outcome.delivery == .sent
            ? "long-pressed [" + String(Int(x)) + "," + String(Int(y)) + "]"
            : "Hands action failed: long press may not have reached the app: " + (outcome.code ?? "no reply")
    }

    /// Two quick taps at a point: selects a word in editable text.
    static func doubleTap(_ x: Double, _ y: Double) -> String {
        let point = PKTouchPoint.at(CGPoint(x: x, y: y), offset: 0)
        let first = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().touch([[point]], timeout: 10)
        }
        guard first.delivery == .sent else {
            return "Hands action failed: double tap may not have reached the app: " + (first.code ?? "no reply")
        }
        Thread.sleep(forTimeInterval: 0.12)
        let second = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().touch([[point]], timeout: 10)
        }
        return second.delivery == .sent
            ? "double-tapped [" + String(Int(x)) + "," + String(Int(y)) + "]"
            : "Hands action failed: double tap may not have reached the app: " + (second.code ?? "no reply")
    }

    static func type(_ text: String) -> String {
        let outcome = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().type(text, timeout: 10)
        }
        return outcome.delivery == .sent
            ? "typed " + String(text.count) + " character(s)"
            : "Hands action failed: typing may not have reached the app: " + (outcome.code ?? "no reply")
    }

    /// A one-finger drag across the middle of the screen: stand-in for the swipe directions.
    static func swipe(_ direction: String) -> String {
        let bounds = inProcessQueue.sync { PKInProcess.shared().displayGeometry().bounds }
        let width = bounds.width > 1 ? Double(bounds.width) : 390.0
        let height = bounds.height > 1 ? Double(bounds.height) : 844.0
        let cx = width / 2
        let cy = height / 2
        let distance = min(width, height) * 0.3
        let fromX: Double, fromY: Double, toX: Double, toY: Double
        switch direction.lowercased() {
        case "down": (fromX, fromY, toX, toY) = (cx, cy - distance, cx, cy + distance)
        case "left": (fromX, fromY, toX, toY) = (cx + distance, cy, cx - distance, cy)
        case "right": (fromX, fromY, toX, toY) = (cx - distance, cy, cx + distance, cy)
        default:     (fromX, fromY, toX, toY) = (cx, cy + distance, cx, cy - distance)
        }
        let start = PKTouchPoint.at(CGPoint(x: fromX, y: fromY), offset: 0)
        let end = PKTouchPoint.at(CGPoint(x: toX, y: toY), offset: 0.4)
        let outcome = inProcessQueue.sync { () -> PKOutcome in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().touch([[start, end]], timeout: 10)
        }
        return outcome.delivery == .sent
            ? "swiped " + direction
            : "Hands action failed: swipe may not have reached the app: " + (outcome.code ?? "no reply")
    }

    static func press(_ name: String) -> String {
        let mapped = ["home": "home", "lock": "lock", "volume_up": "volumeUp",
                      "volume_down": "volumeDown", "volumeup": "volumeUp",
                      "volumedown": "volumeDown"][name.lowercased()] ?? name
        let error = inProcessQueue.sync { () -> String? in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().press(mapped)
        }
        return error == nil ? "pressed " + name : "Hands action failed: button failed: " + (error ?? "unknown")
    }

    static func launch(_ bundle: String) -> String {
        let error = inProcessQueue.sync { () -> String? in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().app(bundle, action: "launch")
        }
        return error == nil ? "launched " + bundle : "Hands action failed: launch failed: " + (error ?? "unknown")
    }

    /// Brings a running app forward by its bundle id: used to return to nanoMuse after a task.
    static func activate(_ bundle: String) -> String {
        let error = inProcessQueue.sync { () -> String? in
            _ = PKInProcess.shared().prepare()
            return PKInProcess.shared().app(bundle, action: "activate")
        }
        return error == nil ? "activated " + bundle : "Hands action failed: activate failed: " + (error ?? "unknown")
    }
}