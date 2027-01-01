// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftTerm
import UIKit

/// The terminal's colours: the app's theme underneath, and whatever the host
/// chose with OSC 4, 10, 11 and 12 on top of it. Android's `bd809ae`, and
/// `e9462323` for the cursor.
///
/// ## Who does what
///
/// SwiftTerm already does the protocol: it sets a palette entry for OSC 4, the
/// default text and background for OSC 10 and 11, answers the question forms
/// (`OSC 11 ; ?` is how an editor finds out whether it is on a light terminal),
/// and takes the palette back for OSC 104. What it does not have is **110 and
/// 111**, which put the two defaults back, and those are registered here — and
/// 112, which it has but answers with its own caret rather than the theme's.
/// OSC 12 it parses and never shows on iOS; see ``refreshCaret()``.
///
/// ## Why the choices are written down
///
/// They outlive a change of theme, as on Android — that was his call there: a
/// phone that turns dark at sunset must not throw away a scheme the host asked
/// for, in the middle of a session, because of a clock. Only 104, 110 and 111
/// take them back, or the session ending.
///
/// But installing a theme in SwiftTerm is destructive. `installColors`
/// rebuilds all 256 entries, overrides included, and the default colours are
/// plain assignments. Nor can the overrides be read back: SwiftTerm's palette
/// is internal. So the host's choices are noted on the way in, by watching the
/// bytes the sink hands over (``hostSent(_:)``), and after a theme change they
/// are given back to SwiftTerm the way they first arrived — as the sequences
/// the host sent, fed straight to the terminal, which reaches entries 16-255
/// as well, where no public API does.
///
/// ## The bug this replaced
///
/// The theme used to be re-applied whenever the terminal's default colours
/// differed from the theme's, and the host view runs that on every pass of
/// SwiftUI — every `cd`, because it changes the tab title. So a background a
/// host set with OSC 11 was thrown away at the next title change, and a palette
/// entry with it. Measured on 24/12/2026 in `HostColourTests` before the fix.
@MainActor
final class TerminalColours {

    private weak var terminal: TerminalView?

    /// The theme last installed, or nil before the first. Compared, not the
    /// terminal's own colours, which a host is allowed to have changed.
    private(set) var theme: TerminalPalette?

    /// What the host has chosen, as it sent it.
    private(set) var chosen = HostColourChoices()

    private var watcher = OSCWatcher()

    /// A theme change arrived while the host's bytes were in the middle of a
    /// sequence. Feeding anything then would cut that sequence in two, so the
    /// choices wait for the end of the chunk that finishes it.
    private var replayOwed = false

    /// Told when the background on screen stops or starts being the host's:
    /// the host's colour, or nil for the theme's. For what the app draws
    /// around the terminal — the margin under it — which would otherwise be a
    /// band of the theme's colour between the host's and the key bar. Measured
    /// on a screenshot on 25/12/2026.
    var onScreenBackgroundChange: ((UIColor?) -> Void)?
    private var reportedBackground: UIColor?

    init(terminal: TerminalView) {
        self.terminal = terminal

        // Colours 16-255 as xterm has them, and as Android does — the 6×6×6
        // cube on 0, 95, 135, 175, 215, 255 and the grey ramp from 8 in steps
        // of ten. SwiftTerm 1.20 defaults to `.base16Lab` instead, which
        // interpolates them from the theme's background and text: colour 196
        // was no longer red, and worse, every change of background rebuilt the
        // whole palette, so an OSC 11 from the host threw away every entry it
        // had just set with OSC 4. `.xterm` rebuilds nothing on its own.
        // Found 24/12/2026 by `HostColourTests`.
        terminal.getTerminal().ansi256PaletteStrategy = .xterm

        // Not handled by SwiftTerm at all, so registering takes nothing away.
        // The note of them is taken by the watcher, like every other choice.
        terminal.getTerminal().registerOscHandler(code: 110) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreDefault(foreground: true) }
        }
        terminal.getTerminal().registerOscHandler(code: 111) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreDefault(foreground: false) }
        }
        // SwiftTerm has this one, and puts its own default caret back — not the
        // theme's. Registered to put ours back instead.
        terminal.getTerminal().registerOscHandler(code: 112) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreCursor() }
        }
    }

    /// The theme to draw in. Called on every pass of the host view, so it does
    /// nothing unless the theme itself has changed.
    func use(_ theme: TerminalPalette) {
        guard theme != self.theme, let terminal else { return }
        self.theme = theme

        terminal.installColors(theme.ansi)
        terminal.nativeForegroundColor = theme.foreground
        terminal.nativeBackgroundColor = theme.background
        terminal.caretColor = theme.caret

        appliedCaret = theme.caret

        if !chosen.isEmpty { replayOwed = true }
        replayIfSafe()
        reportBackground()
        refreshCaret()
    }

    /// Bytes from the host, before they reach the terminal.
    func hostSent(_ bytes: Data) {
        watcher.scan(bytes) { chosen.take($0) }
    }

    /// The same bytes, after the terminal has had them.
    func hostBytesApplied() {
        replayIfSafe()
        reportBackground()
        refreshCaret()
    }

    /// The caret last set here, so that one nothing changed is not set again
    /// after every chunk.
    private var appliedCaret: UIColor?

    /// The cursor: the host's OSC 12 colour if it chose one, else the text
    /// colour the cursor has always borrowed — the host's text colour if it
    /// chose one, as Android does (`e9462323`), since a scheme that recoloured
    /// the text and said nothing about the cursor meant the cursor to follow
    /// it. Always at the theme caret's alpha, as Android draws it.
    ///
    /// ⚠️ OSC 12 is applied **here**, not by SwiftTerm, though SwiftTerm parses
    /// it. Its parser tells the view through `setCursorColor(source:color:)`,
    /// and the iOS view implements only the three-argument form, so the call
    /// lands on the protocol's default, which just stores the colour in
    /// `Terminal.cursorColor`: on iOS the caret never changed (SwiftTerm
    /// 1.20, found 01/01/2027 by `HostColourTests`). The default cannot be
    /// overridden from a subclass — the witness is SwiftTerm's — so the stored
    /// colour is read back from there.
    private func refreshCaret() {
        guard let terminal, let theme else { return }
        let alpha = theme.caret.cgColor.alpha
        let wanted: UIColor
        if chosen.cursor != nil, let cursor = terminal.getTerminal().cursorColor {
            wanted = UIColor(
                red: CGFloat(cursor.red) / 65535, green: CGFloat(cursor.green) / 65535,
                blue: CGFloat(cursor.blue) / 65535, alpha: alpha
            )
        } else if chosen.foreground != nil {
            wanted = terminal.nativeForegroundColor.withAlphaComponent(alpha)
        } else {
            wanted = theme.caret
        }
        guard wanted != appliedCaret else { return }
        appliedCaret = wanted
        terminal.caretColor = wanted
    }

    /// OSC 112: the host's cursor colour taken back. The terminal's own record
    /// of it goes too, so a question (`OSC 12 ; ?`) is answered with the
    /// colour on screen rather than the one withdrawn.
    private func restoreCursor() {
        terminal?.getTerminal().cursorColor = nil
        appliedCaret = nil
        refreshCaret()
    }

    /// Read off the terminal rather than worked out from the spec: SwiftTerm
    /// has parsed it already, and while the choices wait to be given back
    /// after a theme change the terminal is, correctly, on the theme's.
    private func reportBackground() {
        let now = chosen.background == nil ? nil : terminal?.nativeBackgroundColor
        guard now != reportedBackground else { return }
        reportedBackground = now
        onScreenBackgroundChange?(now)
    }

    private func replayIfSafe() {
        guard replayOwed, watcher.isAtGround, let terminal else { return }
        replayOwed = false
        let bytes = chosen.replay
        if !bytes.isEmpty { terminal.feed(byteArray: ArraySlice(bytes)) }
    }

    private func restoreDefault(foreground: Bool) {
        guard let terminal, let theme else { return }
        if foreground {
            terminal.nativeForegroundColor = theme.foreground
        } else {
            terminal.nativeBackgroundColor = theme.background
        }
    }
}

/// The colours a host has chosen over a session, kept as the specs it sent.
///
/// Specs rather than colours because they go back the way they came: fed to
/// SwiftTerm again after a theme change, which parses them exactly as it did
/// the first time.
struct HostColourChoices: Equatable {

    /// Palette entry → spec, for OSC 4.
    private(set) var palette: [Int: String] = [:]
    /// OSC 10.
    private(set) var foreground: String?
    /// OSC 11.
    private(set) var background: String?
    /// OSC 12, the cursor.
    private(set) var cursor: String?

    var isEmpty: Bool { palette.isEmpty && foreground == nil && background == nil && cursor == nil }

    /// One OSC string, without its introducer or terminator: `4;1;#ff0000`.
    mutating func take(_ osc: String) {
        let parts = osc.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, let command = Int(first.trimmingCharacters(in: .whitespaces)) else { return }
        let arguments = Array(parts.dropFirst())

        switch command {
        case 4:
            // Pairs, because `4;1;#ff0000;2;#00ff00` is how the scripts that
            // install a colour scheme send it.
            var i = 0
            while i + 1 < arguments.count {
                if let index = Int(arguments[i].trimmingCharacters(in: .whitespaces)),
                   (0...255).contains(index),
                   let spec = Self.colourSpec(arguments[i + 1]) {
                    palette[index] = spec
                }
                i += 2
            }
        case 10, 11, 12:
            // A chain: `10;fg;bg;cursor` sets all three, each argument
            // belonging to the next command along.
            for (offset, argument) in arguments.enumerated() {
                guard let spec = Self.colourSpec(argument) else { continue }
                switch command + offset {
                case 10: foreground = spec
                case 11: background = spec
                case 12: cursor = spec
                default: break
                }
            }
        case 104:
            let indices = arguments.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if indices.isEmpty {
                palette = [:]
            } else {
                for index in indices { palette[index] = nil }
            }
        case 110:
            foreground = nil
        case 111:
            background = nil
        case 112:
            cursor = nil
        default:
            break
        }
    }

    /// The sequences that put every choice back, palette first.
    var replay: [UInt8] {
        var out = ""
        for index in palette.keys.sorted() {
            out += "\u{1b}]4;\(index);\(palette[index]!)\u{07}"
        }
        if let foreground { out += "\u{1b}]10;\(foreground)\u{07}" }
        if let background { out += "\u{1b}]11;\(background)\u{07}" }
        if let cursor { out += "\u{1b}]12;\(cursor)\u{07}" }
        return Array(out.utf8)
    }

    /// The spec, trimmed, if it is one that sets a colour: `#rgb` through
    /// `#rrrrggggbbbb`, or `rgb:r/g/b` with one to four hex digits a channel —
    /// what X11 accepts and Android reads. A question (`?`) or anything else
    /// sets nothing, and noting it would put back something the terminal never
    /// took.
    static func colourSpec(_ text: String) -> String? {
        let spec = text.trimmingCharacters(in: .whitespaces)
        func isHex(_ part: Substring) -> Bool {
            (1...4).contains(part.count) && part.allSatisfy(\.isHexDigit)
        }
        if spec.hasPrefix("#") {
            let hex = spec.dropFirst()
            guard !hex.isEmpty, hex.count % 3 == 0, (1...4).contains(hex.count / 3),
                  hex.allSatisfy(\.isHexDigit) else { return nil }
            return spec
        }
        if spec.lowercased().hasPrefix("rgb:") {
            let channels = spec.dropFirst(4).split(separator: "/", omittingEmptySubsequences: false)
            guard channels.count == 3, channels.allSatisfy(isHex) else { return nil }
            return spec
        }
        return nil
    }
}

/// Finds the OSC strings in a byte stream that arrives in pieces, and knows
/// whether the stream is between sequences.
///
/// Enough of a VT parser for those two questions and no more: escape, CSI,
/// OSC, and the other strings (DCS, SOS, PM, APC), each followed only far
/// enough to know where it ends. CAN and SUB abandon whatever is open.
struct OSCWatcher {

    private enum State {
        case ground, escape, escapeIntermediate, csi, osc, string
    }

    private var state = State.ground
    private var body: [UInt8] = []
    private var overflowed = false

    /// A colour scheme for all 256 entries is about 4 KB. Past this the string
    /// is read to its end and dropped, as Android's `MAX_OSC` does.
    static let limit = 16 * 1024

    /// True between sequences, where anything fed to the terminal begins
    /// cleanly and ends cleanly.
    var isAtGround: Bool { state == .ground }

    mutating func scan(_ bytes: Data, _ found: (String) -> Void) {
        // Most chunks are text with no escape in them, and leave the stream as
        // they found it.
        if state == .ground, !bytes.contains(0x1B) { return }
        for byte in bytes { step(byte, found) }
    }

    private mutating func step(_ byte: UInt8, _ found: (String) -> Void) {
        if byte == 0x18 || byte == 0x1A {
            state = .ground
            return
        }
        if byte == 0x1B {
            // An ESC ends a string — ESC \ is the string terminator, and
            // anything else after it is a new sequence, which also ends it.
            if state == .osc { finishOSC(found) }
            state = .escape
            return
        }

        switch state {
        case .ground:
            break
        case .escape:
            switch byte {
            case UInt8(ascii: "["): state = .csi
            case UInt8(ascii: "]"):
                state = .osc
                body = []
                overflowed = false
            case UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"):
                state = .string
            case 0x20...0x2F: state = .escapeIntermediate
            case 0x00...0x1F: break
            default: state = .ground
            }
        case .escapeIntermediate:
            if (0x30...0x7E).contains(byte) { state = .ground }
        case .csi:
            if (0x40...0x7E).contains(byte) { state = .ground }
        case .osc:
            if byte == 0x07 {
                finishOSC(found)
                state = .ground
            } else if byte >= 0x20 {
                if body.count < Self.limit { body.append(byte) } else { overflowed = true }
            }
        case .string:
            break
        }
    }

    private mutating func finishOSC(_ found: (String) -> Void) {
        defer { body = []; overflowed = false }
        guard !overflowed else { return }
        found(String(decoding: body, as: UTF8.self))
    }
}
