// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A real mouse or trackpad on the terminal: press, release, drag and hover,
/// for an application that asked for them. Android's `5babda9` (#23).
///
/// Only a pointer reaches any of it — a finger's path is untouched, and a tap
/// is a click only through the session's tap-as-click switch. The mode in
/// force decides what counts: `?1000` wants buttons and nothing else, `?1002`
/// adds movement while a button is held, `?1003` adds movement with none,
/// which only a pointer can do.
enum MousePointer {

    enum Kind { case press, release, drag, hover }

    /// Whether the far end's mode asks for this kind of report.
    ///
    /// X10 (`?9`) has presses and nothing else, not even releases.
    static func modeWants(_ kind: Kind, mode: Terminal.MouseMode) -> Bool {
        switch kind {
        case .press: mode != .off
        case .release: mode != .off && mode != .x10
        case .drag: mode == .buttonEventTracking || mode == .anyEvent
        case .hover: mode == .anyEvent
        }
    }

    /// 0 left, 1 middle, 2 right — the wire's numbering — or nil for a press
    /// naming none of them.
    static func button(for mask: UIEvent.ButtonMask) -> Int? {
        if mask.contains(.primary) { return 0 }
        if mask.contains(.button(3)) { return 1 }
        if mask.contains(.secondary) { return 2 }
        return nil
    }

    /// Sends one report at `cell`, if the mode wants it.
    ///
    /// The bytes are SwiftTerm's, in whichever encoding the application chose.
    /// One thing is lost there that Android keeps: SwiftTerm's SGR release
    /// always names button 0, because its encoder writes a release as "3" and
    /// the SGR writer masks that off — and which encoding is in force is
    /// private, so it cannot be done here instead. Releases are rarely read
    /// for their button; presses, which are, come out right.
    static func send(
        _ kind: Kind,
        button: Int,
        cell: (col: Int, row: Int, x: Int, y: Int),
        modifiers: UIKeyModifierFlags,
        to emulator: Terminal
    ) {
        guard modeWants(kind, mode: emulator.mouseMode) else { return }
        let shift = modifiers.contains(.shift)
        let meta = modifiers.contains(.alternate)
        let control = modifiers.contains(.control)
        switch kind {
        case .press, .release:
            let flags = emulator.encodeButton(
                button: button, release: kind == .release, shift: shift, meta: meta, control: control
            )
            emulator.sendEvent(buttonFlags: flags, x: cell.col, y: cell.row, pixelX: cell.x, pixelY: cell.y)
        case .drag:
            let flags = emulator.encodeButton(button: button, release: false, shift: shift, meta: meta, control: control)
            emulator.sendMotion(buttonFlags: flags, x: cell.col, y: cell.row, pixelX: cell.x, pixelY: cell.y)
        case .hover:
            // 3 is "no button", and a hover has none. The modifiers ride on
            // it as on any report, when the mode sends them.
            var flags = 3
            if emulator.mouseMode.sendsModifiers() {
                if shift { flags |= 4 }
                if meta { flags |= 8 }
                if control { flags |= 16 }
            }
            emulator.sendMotion(buttonFlags: flags, x: cell.col, y: cell.row, pixelX: cell.x, pixelY: cell.y)
        }
    }
}

/// Recognises a pointer's button going down on the terminal, follows it while
/// it is held, and lets it go — and fails at once for anything else, so a
/// finger, or a pointer nobody is asking about, goes on to the gestures it
/// always went to.
///
/// It recognises at the press rather than at the release, so the taps on the
/// same view — SwiftTerm's, which raises the keyboard, and ours, which brings
/// the title bar back — never see a click the application has had.
final class MousePointerRecognizer: UIGestureRecognizer {

    /// Whether a pointer event would be reported now. Asked at the press.
    var wantsPointer: () -> Bool = { false }

    /// Where a report goes, with the point in the view's coordinates.
    var report: (MousePointer.Kind, Int, CGPoint, UIKeyModifierFlags) -> Void = { _, _, _, _ in }

    private var held: Int?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard held == nil, touches.count == 1, let touch = touches.first,
              touch.type == .indirectPointer, wantsPointer(),
              let button = MousePointer.button(for: event.buttonMask) else {
            if held == nil { state = .failed }
            return
        }
        held = button
        report(.press, button, touch.location(in: view), modifierFlags)
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let held, let touch = touches.first else { return }
        report(.drag, held, touch.location(in: view), modifierFlags)
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let held, let touch = touches.first else {
            state = .failed
            return
        }
        // The button state is already empty by the time it comes up, which is
        // why the one that went down was remembered.
        report(.release, held, touch.location(in: view), modifierFlags)
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        // A press the application heard about has to be let go of too, or it
        // believes the button is still down.
        if let held, let touch = touches.first {
            report(.release, held, touch.location(in: view), modifierFlags)
        }
        state = .cancelled
    }

    override func reset() {
        super.reset()
        held = nil
    }
}
