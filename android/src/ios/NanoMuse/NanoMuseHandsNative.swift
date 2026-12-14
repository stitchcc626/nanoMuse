//
//  NanoMuseHandsNative.swift
//  nanoMuse
//
//  The C ABI of the trimmed PokiLauncher (JosssphZhou/poki, AGPL-3.0, HandsNative/launcher):
//  on-device pairing (iOS 27, Settings > Privacy & Security > Developer Mode > Pair) and mounting
//  the developer disk image over the loopback 10.7.0.1, which the in-app XCTest session needs.
//

import Foundation

/// Where the Hands setup keeps its keys and the developer disk image, inside the app's own
/// container. A re-sign keeps the container, so setup survives a new signature.
enum NanoMuseHandsFiles {
    static var support: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NanoMuseHands", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// The pairing file the launcher reads: an RPPairing file (made on this iPhone) or a lockdown
    /// pairing plist (imported from a computer).
    static var pairingFile: URL { support.appendingPathComponent("pairing.plist") }
    static var ddiDirectory: URL {
        let url = support.appendingPathComponent("ddi", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// A file the mounted developer disk image puts on the phone, as this process sees it.
    static let ddiMarker = "/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation"
    static var ddiMarkerPresent: Bool { FileManager.default.fileExists(atPath: ddiMarker) }
    static var hasPairingFile: Bool {
        FileManager.default.fileExists(atPath: pairingFile.path)
    }
}

/// On-device pairing: the launcher listens and makes the PIN; the app publishes the Bonjour
/// service it describes so Settings > Privacy & Security > Developer Mode lists "Pair with nanoMuse".
final class NanoMuseHandsNativePairing: NSObject, NetServiceDelegate {
    final class Box {
        let onEvent: ([String: Any]) -> Void
        init(_ onEvent: @escaping ([String: Any]) -> Void) { self.onEvent = onEvent }
    }

    enum PairingError: Error, LocalizedError {
        case config
        var errorDescription: String? {
            switch self {
            case .config: return "The pairing did not start. Try again."
            }
        }
    }

    private var handle: OpaquePointer?
    private var box: Unmanaged<Box>?
    private var service: NetService?

    func start(hostName: String, saveTo: URL, onEvent: @escaping ([String: Any]) -> Void) throws {
        cancel()
        let config: [String: String] = [
            "host_name": hostName,
            "out_path": saveTo.path,
            "identity_path": NanoMuseHandsFiles.support.appendingPathComponent("pairing-host.key").path,
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        let kept = Unmanaged.passRetained(Box { [weak self] value in
            guard let event = value["event"] as? String else { return }
            switch event {
            case "advertise":
                DispatchQueue.main.async { self?.publish(value) }
            case "paired", "failed":
                DispatchQueue.main.async { self?.unpublish() }
            default:
                break
            }
            onEvent(value)
        })
        let handle = json.withCString { cString in
            poki_pair_start(cString, { context, text in
                guard let context, let text else { return }
                let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
                if let value = (try? JSONSerialization.jsonObject(with: Data(String(cString: text).utf8))) as? [String: Any] {
                    box.onEvent(value)
                }
            }, kept.toOpaque())
        }
        guard let handle else {
            kept.release()
            throw PairingError.config
        }
        self.handle = handle
        self.box = kept
    }

    func cancel() {
        if let handle { poki_pair_cancel(handle) }
        handle = nil
        if let box {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { box.release() }
        }
        box = nil
        unpublish()
    }

    private func publish(_ value: [String: Any]) {
        unpublish()
        guard let type = value["service_type"] as? String,
              let instance = value["instance"] as? String,
              let port = value["port"] as? Int else { return }
        let service = NetService(domain: "local.", type: type.hasSuffix(".") ? type : type + ".",
                                 name: instance, port: Int32(port))
        if let txt = value["txt"] as? [String: Any] {
            service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data(String(describing: $0).utf8) }))
        }
        service.delegate = self
        service.publish()
        self.service = service
    }

    private func unpublish() {
        service?.stop()
        service = nil
    }

    func netServiceDidPublish(_ sender: NetService) {}
    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {}
}

/// The blocking DDI call. Run it off the main thread: it opens the loopback tunnel, verifies the
/// pairing and mounts the developer disk image.
enum NanoMuseHandsNative {
    static func prepareDDI(pairingFile: URL, ddiDir: URL) -> [String: Any] {
        let config: [String: Any] = [
            "device_address": "10.7.0.1",
            "pairing_file": pairingFile.path,
            "host_name": "nanoMuse",
            "ddi_dir": ddiDir.path,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else {
            return ["ok": false, "detail": "The launcher configuration could not be built."]
        }
        let pointer = json.withCString { poki_ddi_prepare($0) }
        defer { if let pointer { poki_string_free(pointer) } }
        guard let pointer else {
            return ["ok": false, "detail": "The native launcher returned nothing."]
        }
        let text = String(cString: pointer)
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return ["ok": false, "detail": text]
        }
        return object
    }
}
