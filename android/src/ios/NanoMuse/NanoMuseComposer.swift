//
//  NanoMuseComposer.swift
//  nanoMuse
//
//  Muse's composer pill, used by AIChatView when the Muse shell is on: one
//  row on a flat grey capsule — plus on the left, the field in the middle,
//  the mic on the right while there is nothing to send, the send arrow once
//  there is, the stop square while the agent answers. Bare glyphs for plus
//  and mic; send and stop sit on the chat's ink disc (black in light, white
//  in dark, the glyph in the canvas colour), as Android's send since #331.
//  Android: the `nmPill` branch of ChatScreen.kt.
//

import SwiftUI
import UIKit

/// The pill's row. AIChatView hands it the text field it already builds and
/// the actions its own buttons run, so the behaviour is upstream's and only
/// the look is Muse's.
struct NanoMuseComposerPill<Field: View>: View {
    /// Text or an attachment is in the composer.
    var hasContent: Bool
    var isProcessing: Bool
    var canSend: Bool
    var canEnqueue: Bool
    var onCamera: () -> Void
    var onPhotos: () -> Void
    var onFile: () -> Void
    /// An image on the pasteboard, as an attachment. The pill's field is SwiftUI's (0.1.38) and
    /// does not take an image paste the way upstream's text view did; the plus menu offers it
    /// whenever the pasteboard holds one.
    var onPasteImage: (UIImage) -> Void
    /// The slash commands: the "/" button has no seat in the pill, so they open from the plus menu.
    var onCommands: () -> Void
    var onMic: () -> Void
    var onSend: () -> Void
    var onEnqueue: () -> Void
    var onStop: () -> Void
    /// Shows the built-in voice panel mic glyph when the composer is empty. Defaults off so
    /// keyboard dictation is preferred instead of the built-in online recognizer.
    var showMicButton: Bool = NanoMuseVoicePrefs.defaultShowVoiceInput
    /// Shows a compact expand button above the trailing action when the prompt spans multiple lines.
    var showExpand: Bool = false
    var onExpand: (() -> Void)? = nil
    @ViewBuilder var field: () -> Field

    @State private var showAttachMenu = false
    @State private var showTargetMenu = false
    /// Where the agent works for this chat: the Linux sandbox, the iPhone, or the AI's choice.
    @AppStorage(NanoMuseAgentTarget.key) private var agentTarget = NanoMuseAgentTarget.auto.rawValue
    @Environment(\.colorScheme) private var scheme

    private let glyph: CGFloat = 40
    /// The send disc's diameter, the size the `arrow.up.circle.fill` glyph had.
    private let disc: CGFloat = 30

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            plusButton
            agentTargetButton
            // One line as tall as a glyph, so its text sits on the plus and the mic's centre line;
            // the row stays bottom-aligned, so a longer text keeps them level with its last line.
            field()
                .padding(.vertical, max(4, (glyph - NanoMuseComposerWatch.fieldFloor) / 2))
            VStack(spacing: 2) {
                if showExpand, let onExpand {
                    Button(action: onExpand) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: glyph, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(AppLocalized("Expand editor")))
                }
                trailingButton
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    // MARK: Plus

    /// iOS 16's Menu misaligns inside an HStack with the keyboard up (upstream's note), so the
    /// sheet form is used there and the Menu from iOS 17 on.
    @ViewBuilder
    private var plusButton: some View {
        let icon = Image(systemName: "plus")
            .font(.system(size: 22, weight: .regular))
            .foregroundStyle(Color.primary)
            .frame(width: glyph, height: glyph)
            .contentShape(Circle())
            .accessibilityLabel(Text("Add attachment", comment: "VoiceOver label for the attachment button"))
        if #available(iOS 17, *) {
            Menu {
                attachItems
            } label: {
                icon
            }
        } else {
            Button { showAttachMenu = true } label: { icon }
                .buttonStyle(.plain)
                .confirmationDialog("Add Attachment", isPresented: $showAttachMenu) {
                    attachItems
                }
        }
    }

    @ViewBuilder
    private var attachItems: some View {
        Button(action: onCamera) { Label("Take Photo", systemImage: "camera") }
        Button(action: onPhotos) { Label("Choose Photos & Videos", systemImage: "photo.on.rectangle") }
        Button(action: onFile) { Label("Add File", systemImage: "doc") }
        // `hasImages` reads only the pasteboard's types, so no paste banner; the image itself is
        // read when the person asks for it.
        if UIPasteboard.general.hasImages {
            Button {
                if let image = UIPasteboard.general.image { onPasteImage(image) }
            } label: {
                Label(AppLocalized("Paste image"), systemImage: "doc.on.clipboard")
            }
        }
        Button(action: onCommands) { Label(AppLocalized("Commands"), systemImage: "terminal") }
    }

    // MARK: Execution target

    /// The target button beside the plus: a sparkle when the AI decides, a desktop when the chat
    /// works in the Linux sandbox, a phone when it works on the iPhone itself.
    @ViewBuilder
    private var agentTargetButton: some View {
        let current = NanoMuseAgentTarget(rawValue: agentTarget) ?? .auto
        let label = HStack(spacing: 3) {
            Image(systemName: current.symbol)
                .font(.system(size: 15, weight: .medium))
            if current != .auto {
                Text(current == .sandbox ? AppLocalized("Sandbox") : AppLocalized("iPhone"))
                    .font(.system(size: 11, weight: .medium))
            }
        }
        .foregroundStyle(current == .auto ? Color.secondary : Color.primary)
        .frame(minWidth: 30, minHeight: glyph)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .accessibilityLabel(Text(AppLocalized("Execution target")))
        if #available(iOS 17, *) {
            Menu {
                Picker(AppLocalized("Execution target"), selection: $agentTarget) {
                    Label(AppLocalized("Auto (AI decides)"), systemImage: "sparkles").tag(NanoMuseAgentTarget.auto.rawValue)
                    Label(AppLocalized("Sandbox (Linux)"), systemImage: "desktopcomputer").tag(NanoMuseAgentTarget.sandbox.rawValue)
                    Label(AppLocalized("My iPhone"), systemImage: "iphone").tag(NanoMuseAgentTarget.iphone.rawValue)
                }
            } label: {
                label
            }
        } else {
            Button { showTargetMenu = true } label: { label }
                .buttonStyle(.plain)
                .confirmationDialog(AppLocalized("Execution target"), isPresented: $showTargetMenu) {
                    Button(AppLocalized("Auto (AI decides)")) { agentTarget = NanoMuseAgentTarget.auto.rawValue }
                    Button(AppLocalized("Sandbox (Linux)")) { agentTarget = NanoMuseAgentTarget.sandbox.rawValue }
                    Button(AppLocalized("My iPhone")) { agentTarget = NanoMuseAgentTarget.iphone.rawValue }
                }
        }
    }

    // MARK: Mic · send · stop

    /// A glyph on the ink disc: the send arrow, and the stop square while the agent answers.
    /// Enabled: the disc in the ink colour, the glyph in the canvas colour. Disabled (nothing
    /// sendable yet): the disc a faint wash of the ink and the glyph at 40 percent, Android's
    /// `nmSendBg` / `nmSendFg`.
    private func inkDisc(_ symbol: String, enabled: Bool) -> some View {
        ZStack {
            Circle()
                .fill(enabled ? NanoMuseTones.ink : NanoMuseTones.ink.opacity(scheme == .dark ? 0.15 : 0.08))
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(enabled ? NanoMuseTones.onInk : Color.primary.opacity(0.4))
        }
        .frame(width: disc, height: disc)
        .frame(width: glyph, height: glyph)
    }

    @ViewBuilder
    private var trailingButton: some View {
        if isProcessing && canEnqueue {
            Button(action: onEnqueue) {
                inkDisc("arrow.up", enabled: true)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(Text("Add to queue", comment: "VoiceOver label for the send button while a reply is generating"))
        } else if isProcessing {
            Button(action: onStop) {
                inkDisc("stop.fill", enabled: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Stop generating", comment: "VoiceOver label for the stop button"))
        } else if hasContent || !showMicButton {
            Button(action: onSend) {
                inkDisc("arrow.up", enabled: canSend)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(Text("Send", comment: "VoiceOver label for the send button"))
        } else {
            Button(action: onMic) {
                Image(systemName: "mic")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(Color.primary)
                    .frame(width: glyph, height: glyph)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Voice input", comment: "Mic button opens voice panel"))
        }
    }
}
