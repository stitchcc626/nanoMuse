//
//  NanoMuseHandsServices.swift
//  nanoMuse
//
//  The pieces the in-app automation setup needs, following JosssphZhou/poki (AGPL-3.0):
//  developer disk image download and verify, the local connection probe at 10.7.0.1 (LocalDevVPN or
//  another proxy app reflects it to this iPhone), the Bonjour lookup of the remote pairing port, the
//  127.0.0.1:47684 listener the "Poki Loopback" shortcut asks, and the background keeper.
//

import Foundation
import Network
import CoreLocation
import CryptoKit
import UIKit

// MARK: - Developer disk image

enum NanoMuseHandsDiskImage {
    enum Kind: String {
        case cryptex, personalized

        static func forSystem(major: Int, minor: Int) -> Kind {
            major > 26 || (major == 26 && minor >= 4) ? .cryptex : .personalized
        }
        static var current: Kind {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            return forSystem(major: version.majorVersion, minor: version.minorVersion)
        }
        var mirror: URL {
            let name = self == .cryptex ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized"
            return URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/" + name)!
        }
        var files: [String] {
            let shared = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
            return self == .cryptex ? shared + ["Image.dmg.cryptex_info", "Image.dmg.root_hash"] : shared
        }
        var cryptexOnlyFiles: [String] { ["Image.dmg.cryptex_info", "Image.dmg.root_hash"] }
        var payloadKeys: [String] {
            self == .cryptex
                ? ["Cryptex1,GenericDmg", "Cryptex1,GenericTrustCache", "Cryptex1,CryptexInfoPlist", "Cryptex1,GenericVolume"]
                : ["PersonalizedDMG", "LoadableTrustCache"]
        }
    }

    struct Problem: Error, CustomStringConvertible {
        let description: String
    }

    /// The build of a verified image in dir; throws when anything is missing or does not match.
    @discardableResult
    static func verify(_ dir: URL, kind: Kind = .current) throws -> String {
        if kind == .personalized,
           kind.cryptexOnlyFiles.contains(where: { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
            throw Problem(description: "the image here is a cryptex, and this iOS takes the personalized image")
        }
        let payloadKeys = kind.payloadKeys
        let manifestURL = dir.appendingPathComponent("BuildManifest.plist")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Problem(description: "BuildManifest.plist is missing or unreadable")
        }
        let identities = manifest["BuildIdentities"] as? [[String: Any]] ?? []
        let candidates = identities.compactMap { $0["Manifest"] as? [String: Any] }
            .filter { entries in payloadKeys.allSatisfy { entries[$0] != nil } }
        guard !candidates.isEmpty else {
            throw Problem(description: "BuildManifest.plist has no " + (kind == .cryptex ? "Cryptex1" : "personalized image") + " build identity")
        }
        var first: Problem?
        var hashes: [String: Data] = [:]
        for entries in kind == .cryptex ? Array(candidates.prefix(1)) : candidates {
            do {
                try check(entries, keys: payloadKeys, in: dir, hashes: &hashes)
                return manifest["ProductBuildVersion"] as? String ?? "unknown"
            } catch let problem as Problem {
                if first == nil { first = problem }
                if !problem.description.hasSuffix("digest") { throw problem }
            }
        }
        throw first ?? Problem(description: "the image matches no build identity")
    }

    private static func check(_ entries: [String: Any], keys: [String], in dir: URL, hashes: inout [String: Data]) throws {
        for key in keys {
            let entry = entries[key] as? [String: Any]
            guard let path = (entry?["Info"] as? [String: Any])?["Path"] as? String, !path.isEmpty,
                  !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
                  let digest = entry?["Digest"] as? Data else {
                throw Problem(description: "BuildManifest.plist gives no usable path or digest for " + key)
            }
            if hashes[path] == nil {
                guard let bytes = try? Data(contentsOf: dir.appendingPathComponent(path)) else {
                    throw Problem(description: path + " is missing")
                }
                hashes[path] = Data(SHA384.hash(data: bytes))
            }
            guard hashes[path] == digest else {
                throw Problem(description: path + " does not match its SHA-384 digest")
            }
        }
    }

    /// Makes sure dir holds a verified image, downloading it when it does not. Files land in a
    /// sibling directory first and move into place only after every digest matches.
    static func ensure(in dir: URL, kind: Kind = .current, progress: @escaping (String) -> Void) async throws -> String {
        if let build = try? verify(dir, kind: kind) { return build }
        let fm = FileManager.default
        let partial = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".partial")
        try? fm.removeItem(at: partial)
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        do {
            for name in kind.files {
                progress("Downloading " + name + "…")
                var request = URLRequest(url: kind.mirror.appendingPathComponent(name))
                request.timeoutInterval = 120
                let (body, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw Problem(description: "downloading " + name + " failed")
                }
                try body.write(to: partial.appendingPathComponent(name))
            }
            let build = try verify(partial, kind: kind)
            try? fm.removeItem(at: dir)
            try fm.moveItem(at: partial, to: dir)
            return build
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }
}

// MARK: - Local connection (loopback 10.7.0.1)

enum NanoMuseHandsLoopback {
    static let host = "10.7.0.1"
    static let ports: [UInt16] = [49152, 62078]

    struct ProbeResult {
        var ok: Bool
        var ms: Int
    }

    /// One TCP connect through the loopback. The phone's developer services answer only while a
    /// tunnel (LocalDevVPN, or a proxy app with 10.7.0.1 included) reflects 10.7.0.1 to this iPhone.
    static func tcpProbe(port: UInt16, timeout: TimeInterval = 3) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let queue = DispatchQueue(label: "nanomuse.hands.probe")
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            var finished = false
            let finish: (Bool) -> Void = { ok in
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    static func check() async -> ProbeResult {
        let started = Date()
        for port in ports {
            if await tcpProbe(port: port) {
                return ProbeResult(ok: true, ms: Int(Date().timeIntervalSince(started) * 1000))
            }
        }
        return ProbeResult(ok: false, ms: Int(Date().timeIntervalSince(started) * 1000))
    }

    /// Whether a Wi-Fi interface carries an IPv4 address. iOS does not offer the phone's developer
    /// services on 10.7.0.1 over cellular, even when a VPN reports Connected: poki checks the same
    /// and tells the owner the step needs Wi-Fi.
    static func wifiUp() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            if String(cString: entry.pointee.ifa_name) == "en0" { return true }
        }
        return false
    }

    /// iOS moves its remote pairing service off 49152 when it starts it again; its new port is named
    /// only in the service's Bonjour record (_remotepairing._tcp).
    static func findMovedPort(besides current: UInt16) async -> UInt16? {
        let found = await NanoMuseHandsRemotePairingBrowser.ports(timeout: 3)
        for port in found where port != current {
            if await tcpProbe(port: port) { return port }
        }
        return nil
    }
}

/// One Bonjour search for _remotepairing._tcp and the port of every service it finds.
final class NanoMuseHandsRemotePairingBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var resolved = Set<ObjectIdentifier>()
    private var ports: [UInt16] = []
    private var done: (([UInt16]) -> Void)?

    static func ports(timeout: TimeInterval) async -> [UInt16] {
        let search = NanoMuseHandsRemotePairingBrowser()
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                search.start(timeout: timeout) { ports in continuation.resume(returning: ports) }
            }
        }
    }

    private func start(timeout: TimeInterval, done: @escaping ([UInt16]) -> Void) {
        self.done = done
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { self.finish() }
    }

    private func finish() {
        guard let done else { return }
        self.done = nil
        browser.stop()
        services.forEach { $0.stop() }
        services = []
        done(ports)
    }

    private func finishWhenAllResolved() {
        guard !services.isEmpty, resolved.count == services.count else { return }
        let count = services.count
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if self.services.count == count { self.finish() }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 2.5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        finish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        if let port = UInt16(exactly: sender.port), port != 0, !ports.contains(port) { ports.append(port) }
        resolved.insert(ObjectIdentifier(sender))
        finishWhenAllResolved()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolved.insert(ObjectIdentifier(sender))
        finishWhenAllResolved()
    }
}

// MARK: - The 127.0.0.1:47684 listener the "Poki Loopback" shortcut asks

/// The shared shortcut asks http://127.0.0.1:47684/ready before turning Cellular Data off, and
/// http://127.0.0.1:47684/reconnect to ask the app to bring its connection back. Same endpoints as
/// poki's HistoryReconnect, so the same shared shortcut works with nanoMuse.
final class NanoMuseHandsLoopbackListener: @unchecked Sendable {
    static let shared = NanoMuseHandsLoopbackListener()
    static let port: UInt16 = 47684

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "nanomuse.hands.reconnect")
    /// Answers /ready: true when there is nothing to do (the loopback works).
    var onReady: (@Sendable () async -> Bool)?
    /// Answers /reconnect: true when the connection came back.
    var onReconnect: (@Sendable () async -> Bool)?

    func start() {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
        guard let listener = try? NWListener(using: parameters) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let first = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first.map(String.init) ?? ""
                let ready = first.hasPrefix("GET /ready") || first.hasPrefix("POST /ready")
                let reconnect = first.hasPrefix("GET /reconnect") || first.hasPrefix("POST /reconnect")
                let asks = ready || reconnect
                Task {
                    var body = "not found"
                    if asks {
                        let yes: Bool
                        if ready {
                            yes = await self.onReady?() ?? false
                        } else {
                            yes = await self.onReconnect?() ?? false
                        }
                        body = yes ? "true" : "false"
                    }
                    let answer = "HTTP/1.1 " + (asks ? "200 OK" : "404 Not Found")
                        + "\r\nContent-Type: text/plain\r\nContent-Length: " + String(body.utf8.count)
                        + "\r\nConnection: close\r\n\r\n" + body
                    connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.queue.async { self?.listener?.cancel(); self?.listener = nil }
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

// MARK: - Background keeper

/// The in-app automation only works while nanoMuse runs, so the setup page offers the same trick
/// poki uses: background location (Always) keeps the app, its automation session and its tools up.
final class NanoMuseHandsBackgroundKeeper: NSObject, CLLocationManagerDelegate {
    static let shared = NanoMuseHandsBackgroundKeeper()
    static let changed = Notification.Name("nanomuse.hands.locationChanged")

    private let manager = CLLocationManager()
    private(set) var running = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.pausesLocationUpdatesAutomatically = false
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }
    var always: Bool { manager.authorizationStatus == .authorizedAlways }

    func requestAlways() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func start() {
        guard manager.authorizationStatus == .authorizedAlways else { return }
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        manager.allowsBackgroundLocationUpdates = modes.contains("location")
        manager.startUpdatingLocation()
        running = true
    }

    func stop() {
        manager.stopUpdatingLocation()
        running = false
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways, running {
            manager.startUpdatingLocation()
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}
