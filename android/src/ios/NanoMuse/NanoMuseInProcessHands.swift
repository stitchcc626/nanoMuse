//
//  NanoMuseInProcessHands.swift
//  nanoMuse
//
//  The second Hands path from poki: XCTest automation in this process, through PKInProcess
//  (a port of JosssphZhou/poki's Native/InProcess.m, AGPL-3.0). It opens testmanagerd, turns on
//  Automation Mode, reads the front app's accessibility tree and synthesizes touches and text.
//  Unlike the WDA runner path this needs the developer disk image mounted and Automation Mode
//  allowed; both are checked and explained in Settings, Hands.
//

import Foundation
import UIKit

/// The in-process automation path. Every call blocks in PKInProcess, so all work runs off the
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
            return .unavailable("the developer disk image is not mounted. Connect to a Mac or Windows PC and prepare the phone with Poki Setup, then reopen nanoMuse.")
        }
        let result = prepare()
        guard result["ok"] as? Bool == true else {
            let detail = result["detail"] as? String ?? result["code"] as? String ?? "unknown error"
            return .needsAttention(detail)
        }
        return .ready
    }

    // MARK: - Read

    /// The front app's tree in WebDriverAgent source format, flattened by NanoMuseHands the same
    /// way as the runner path, so the model sees one list whichever path is chosen.
    static func look() -> String {
        var code: NSString? = nil
        guard let xml = inProcessQueue.sync(execute: { () -> String? in
            PKInProcess.shared().sourceXML(nil, code: &code)
        }) else {
            return "Hands look failed: " + (code as String? ?? "the in-process session could not read the screen. Check Automation Mode.")
        }
        let elements = parse(xml)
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

    /// WDA's XML uses <XCUIElementTypeButton label="..." value="..." x="..." .../>.
    private static func parse(_ xml: String) -> [NanoMuseHands.Element] {
        var elements: [NanoMuseHands.Element] = []
        let scanner = Scanner(string: xml)
        while !scanner.isAtEnd {
            guard scanner.scanString("<XCUIElementType") != nil else {
                _ = scanner.scanCharacter()
                continue
            }
            var tag = ""
            scanner.scanUpToString(" ", into: &tag)
            var element = NanoMuseHands.Element()
            element.type = tag
            var attributes: [String: String] = [:]
            while let key = scanAttributeName(scanner), let value = scanAttributeValue(scanner) {
                attributes[key] = value
                if scanner.scanString("/>") != nil { break }
            }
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
        }
        return elements
    }

    private static func scanAttributeName(_ scanner: Scanner) -> String? {
        var name = ""
        guard scanner.scanUpToString("=", into: &name), scanner.scanString("=") != nil else { return nil }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static func scanAttributeValue(_ scanner: Scanner) -> String? {
        guard scanner.scanString("\"") != nil else { return nil }
        var value = ""
        scanner.scanUpToString("\"", into: &value)
        _ = scanner.scanString("\"")
        return value
    }

    // MARK: - Act

    static func tap(_ x: Double, _ y: Double) -> String {
        let point = PKTouchPoint(at: CGPoint(x: x, y: y), offset: 0)
        let outcome = inProcessQueue.sync {
            PKInProcess.shared().touch([[point]], timeout: 10)
        }
        return outcome?.delivery == PKDeliverySent
            ? "tapped [" + String(Int(x)) + "," + String(Int(y)) + "]"
            : "tap may not have reached the app: " + (outcome?.code ?? "no reply")
    }

    static func type(_ text: String) -> String {
        let outcome = inProcessQueue.sync { PKInProcess.shared().type(text, timeout: 10) }
        return outcome?.delivery == PKDeliverySent
            ? "typed " + String(text.count) + " character(s)"
            : "typing may not have reached the app: " + (outcome?.code ?? "no reply")
    }

    static func press(_ name: String) -> String {
        let error = inProcessQueue.sync { PKInProcess.shared().press(name) }
        return error == nil ? "pressed " + name : "button failed: " + (error ?? "unknown")
    }

    static func launch(_ bundle: String) -> String {
        let error = inProcessQueue.sync { PKInProcess.shared().app(bundle, action: "launch") }
        return error == nil ? "launched " + bundle : "launch failed: " + (error ?? "unknown")
    }
}
