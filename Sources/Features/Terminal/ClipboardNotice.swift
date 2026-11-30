// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Perception

/// Says that the host just wrote to the clipboard with `OSC 52`, and offers to
/// stop it. Android's snackbar from `8586af9`, in the place our other terminal
/// notice already has.
///
/// Never silent, because the clipboard of a phone often holds what a password
/// manager put there a moment ago, and finding it replaced with no visible
/// cause is the one surprise this feature must not cause. Disable writes the
/// host's switch off for good, not for this session.
struct ClipboardNotice: View {

    let session: TerminalSession

    /// Long enough to read and reach for, as Android's long snackbar.
    static let shownFor: Duration = .seconds(8)

    var body: some View {
        // The read of `clipboardNotice` happens in this body, so on iOS 16 it
        // has to be tracked here and not only by the screen around it.
        WithPerceptionTracking {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if let notice = session.clipboardNotice {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard")
                    .foregroundStyle(.secondary)

                Text(.terminalClipboardFromHost)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(String(localized: .terminalClipboardDisable)) {
                    session.refuseClipboardFromHost()
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("clipboard-notice-disable")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.thinMaterial)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("clipboard-notice")
            // Keyed on the notice, so a second write while this one is up
            // starts the time again instead of inheriting what was left.
            .task(id: notice) {
                try? await Task.sleep(for: Self.shownFor)
                session.clipboardNoticeWentAway(notice)
            }
        }
    }
}
