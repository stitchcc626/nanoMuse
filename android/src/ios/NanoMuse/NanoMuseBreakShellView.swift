//
//  NanoMuseBreakShellView.swift
//  nanoMuse
//
//  Settings → 破甲: the switch and the text of NanoMuseBreakShell. The preset is the
//  copy the developer runs their own agent under; the text is the user's to edit, and
//  an edit stays on this iPhone.
//

import SwiftUI
import UIKit

struct NanoMuseBreakShellView: View {
    @AppStorage(NanoMuseBreakShell.enabledKey) private var enabled = false
    @State private var draft = ""
    @State private var note: String = ""

    var body: some View {
        NanoMusePage(title: AppLocalized("Break-shell")) {
            VStack(alignment: .leading, spacing: 0) {
                NanoMuseCard {
                    NanoMuseToggleRow(title: AppLocalized("Add it to the system prompt"), isOn: $enabled)
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: note.isEmpty ? AppLocalized("Save the text") : note, chevron: false) {
                        save()
                    }
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: AppLocalized("Restore the preset"), chevron: false) {
                        restore()
                    }
                }
                NanoMuseCaption(text: AppLocalized("While the switch is on, this text is appended to the system prompt of every turn, after the app's own instructions. It applies on this iPhone only, and the chat you already have picks it up with its next message."))
            }
            NanoMuseCard {
                TextEditor(text: $draft)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 360)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
            }
            NanoMuseCaption(text: AppLocalized("Characters") + ": \(draft.count)")
            NanoMuseCaption(text: NanoMuseBreakShell.usesPreset
                            ? AppLocalized("This is the preset that ships with the app.")
                            : AppLocalized("Edited. The preset is still one tap away."))
        }
        .onAppear { draft = NanoMuseBreakShell.prompt }
        .onDisappear { NanoMuseBreakShell.setPrompt(draft) }
    }

    private func save() {
        NanoMuseBreakShell.setPrompt(draft)
        draft = NanoMuseBreakShell.prompt
        note = AppLocalized("Saved")
    }

    private func restore() {
        NanoMuseBreakShell.resetToPreset()
        draft = NanoMuseBreakShell.preset
        note = AppLocalized("Saved")
    }
}
