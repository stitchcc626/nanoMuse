//
//  NanoMuseEnvironmentSwitch.swift
//  nanoMuse
//
//  Tracks which execution environment the agent is using during a turn (the Linux sandbox or
//  the iPhone itself). In "Auto (AI decides)" the agent may move between the two as often as
//  the task needs; when "Ask before switching environments" is on in Settings, Hands, it asks
//  the owner before every move (including the first one in a turn).
//

import Foundation

enum NanoMuseEnvironment: String {
    case sandbox
    case iphone

    var label: String {
        switch self {
        case .sandbox: return "the Linux sandbox"
        case .iphone: return "the iPhone"
        }
    }
}

actor NanoMuseEnvironmentSwitch {
    static let shared = NanoMuseEnvironmentSwitch()
    static let approvalKey = "nanomuse.agent.switchApproval"

    private var current: NanoMuseEnvironment?

    /// Whether the owner asked to confirm each switch between environments.
    static var approvalRequired: Bool {
        UserDefaults.standard.bool(forKey: approvalKey)
    }

    /// A new turn starts with no environment chosen yet.
    func reset() {
        current = nil
    }

    /// Returns nil when the agent may work in `next`, or the sentence to show it when the
    /// owner declined the switch.
    func allow(_ next: NanoMuseEnvironment) async -> String? {
        if current == next { return nil }
        let previous = current
        if Self.approvalRequired {
            if previous == .iphone {
                // The phone is showing another app; bring nanoMuse forward so the owner sees
                // the confirmation sheet.
                let own = Bundle.main.bundleIdentifier ?? "io.github.nanomuse.app"
                _ = await NanoMuseHandsWorker.run { NanoMuseInProcessHands.activate(own) }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let from = previous?.label ?? "no environment yet"
            let allowed = await OffloadPermissionManager.shared.requestEnvironmentSwitch(from: from, to: next.label)
            guard allowed else {
                return "the owner declined switching from " + from + " to " + next.label + ". Stay in " + from + " and continue there, or ask the owner what they want."
            }
        }
        current = next
        return nil
    }
}
