//
//  NanoMuseAgentTarget.swift
//  nanoMuse
//
//  Where the agent works for a chat: the Linux sandbox inside nanoMuse, the iPhone itself
//  (Hands automation), or the AI's own choice from the request. Picked from the composer button;
//  read by the tool list and the system prompt on every request (NanoMuseAgentTarget.current).
//

import Foundation

enum NanoMuseAgentTarget: String, CaseIterable {
    /// The AI decides from the request whether it needs the phone at all.
    case auto
    /// Work in the Linux sandbox (shell_execute etc.); the iPhone automation tools are not offered.
    case sandbox
    /// Work on the iPhone itself (hands_look / hands_do); the sandbox stays a helper.
    case iphone

    static let key = "nanomuse.agent.target"

    static var current: NanoMuseAgentTarget {
        NanoMuseAgentTarget(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }

    var symbol: String {
        switch self {
        case .auto: return "sparkles"
        case .sandbox: return "desktopcomputer"
        case .iphone: return "iphone"
        }
    }

    /// The section appended to the system prompt for this target.
    var promptSection: String {
        switch self {
        case .auto:
            return "\n\nExecution environments: this app has two. The Linux sandbox (shell_execute: a real Linux terminal inside nanoMuse, for files, scripts and computation) and the iPhone itself (hands_look / hands_do: read the screen, tap, type, swipe, launch apps, operating whichever app is in front). Decide from the request whether it needs the phone at all: use the iPhone tools only when the task really needs operating the phone's screen or its apps; otherwise work in the Linux sandbox. The iPhone automation session opens by itself the first time a hands tool is called, so nothing needs turning on beforehand. You may move between the Linux sandbox and the iPhone as often as the task needs within the same turn: do a step in one environment, then switch to the other and back again when that helps. If the owner turned on 'Ask before switching environments' in Settings, Hands, every switch waits for their confirmation; when they decline, stay in the environment you were in. Tapping in hands_do takes the hands_look number as text, e.g. hands_do(tap: \"7\"), a point like \"[120, 240]\", or an element's text when it is unique (e.g. tap: \"Copy\"); longpress (same formats) holds for a second to open press-and-hold menus such as Select All and Copy, and doubletap selects a word. Work quickly: acting is a decision, not a long deliberation. hands_do returns the screen after its actions, so decide the next step from that screen instead of calling hands_look in between (use hands_look only for a fresh read before the first action or after something changed on its own). Put a predictable sequence into one hands_do call with steps, e.g. steps: '[{\"tap\":\"7\"},{\"type\":\"hello world\"}]' or '[{\"tap\":\"Select All\"},{\"tap\":\"Copy\"}]'; each step waits for the screen to settle, so no wait is needed after a tap, and an ambiguous text target is reported rather than guessed. The iPhone's clipboard is readable from the Linux sandbox with the apple-clipboard command (apple-clipboard prints what was copied; apple-clipboard --help lists the options). The owner set automation up in Settings, Hands. When your turn ends, nanoMuse comes back to the front and the automation session closes by itself.\n\n"
        case .sandbox:
            return "\n\nThe owner chose the Linux sandbox as the execution target for this chat: do the work with the Linux sandbox tools (shell_execute etc.). The iPhone automation tools are not offered in this chat.\n\n"
        case .iphone:
            return "\n\nThe owner chose this iPhone as the execution target for this chat: work on the phone itself with hands_look / hands_do (read the screen, tap, type, swipe, launch apps, operating whichever app is in front). The Linux sandbox stays available only as a helper (files, scripts, computation); use it whenever the task needs it and come back to the iPhone afterwards, as often as the task needs. If the owner turned on 'Ask before switching environments' in Settings, Hands, every switch waits for their confirmation. Tapping in hands_do takes the hands_look number as text, e.g. hands_do(tap: \"7\"), a point like \"[120, 240]\", or an element's text when it is unique (e.g. tap: \"Copy\"); longpress (same formats) holds for a second to open press-and-hold menus such as Select All and Copy, and doubletap selects a word. Work quickly: acting is a decision, not a long deliberation. hands_do returns the screen after its actions, so decide the next step from that screen instead of calling hands_look in between (use hands_look only for a fresh read before the first action or after something changed on its own). Put a predictable sequence into one hands_do call with steps, e.g. steps: '[{\"tap\":\"7\"},{\"type\":\"hello world\"}]' or '[{\"tap\":\"Select All\"},{\"tap\":\"Copy\"}]'; each step waits for the screen to settle, so no wait is needed after a tap, and an ambiguous text target is reported rather than guessed. The iPhone's clipboard is readable from the Linux sandbox with the apple-clipboard command (apple-clipboard prints what was copied; apple-clipboard --help lists the options). The iPhone automation session opens by itself the first time a hands tool is called. The owner set automation up in Settings, Hands. When your turn ends, nanoMuse comes back to the front and the automation session closes by itself.\n\n"
        }
    }
}
