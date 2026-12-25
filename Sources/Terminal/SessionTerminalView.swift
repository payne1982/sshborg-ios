// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit

/// SwiftTerm's view, minus the gesture that turns a swipe into a mouse drag,
/// and with a selection that survives the output arriving under it.
///
/// ## The drag
///
/// When the remote app asks for mouse events — tmux with `set -g mouse on`, vim
/// with `set mouse=a` — SwiftTerm installs a pan recogniser that reports the
/// finger as the left button held down and dragged. To tmux that is a selection,
/// so a swipe meant to scroll selected text instead (reported from the phone on
/// 14/09/2026, while Android had already learned to scroll there).
///
/// Android never reports a drag: a swipe becomes wheel notches on the alternate
/// screen and local scrolling everywhere else. `TerminalTouchHandling` does the
/// same here, and this is what keeps SwiftTerm's drag out of its way.
///
/// ## The tap
///
/// SwiftTerm's own taps never click: ``make(frame:)`` turns
/// `allowMouseReporting` off for good. Android's rule since 1.24.0 (`8efbaa3`)
/// is that a tap is a click only when the session's tap-as-click switch is on
/// *and* an application is asking for the mouse, and then it is nothing else —
/// no keyboard, no title bar. That decision lives in `TerminalTouchHandling`,
/// which sends the click itself. Until then SwiftTerm clicked on every tap
/// while the keyboard was up, and raised the keyboard as well.
final class SessionTerminalView: TerminalView {

    /// Told whether the far end is asking for the mouse, each time that
    /// changes. The key bar dims its tap-as-click key on it, and a tap is only
    /// ever a click while it is true.
    var onMouseModeChanged: ((Bool) -> Void)?

    override func mouseModeChanged(source: Terminal) {
        // Deliberately not calling super, which is what installs the drag.
        onMouseModeChanged?(source.mouseMode != .off)
    }

    // MARK: - The selection

    /// While something is selected, a drag belongs to the selection.
    ///
    /// SwiftTerm extends a selection with a pan recogniser of its own, and
    /// nothing arbitrates between it and the scroll view's pan on the same view:
    /// the scroll view won, so dragging a handle scrolled (or, with nothing to
    /// scroll, did nothing) and the selection never grew. Measured on the
    /// simulator on 14/09/2026 — the screenshot after the drag was identical to
    /// the one before it.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer && selectionActive {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }


    // MARK: - The keyboard's idea of where the text is

    /// Stops UIKit painting its selection over the whole screen.
    ///
    /// `TerminalView` conforms to `UITextInput`, and the geometry it owes that
    /// protocol is stubbed: `selectionRects(for:)` answers `bounds` — the entire
    /// view — for any range at all, and so do `firstRect` and `caretRect`
    /// (`iOSTextInput.swift`, unchanged from 1.15.0 through 1.20.0). So the
    /// moment UIKit has something to highlight, it highlights everything.
    ///
    /// That is what "every so often, typing fast, the whole screen goes blue and
    /// then the flash is gone" was, reported from an iPhone 18 Pro on
    /// 26/09/2026. Swipe-typing keeps the word being drawn as *marked text*
    /// while the finger is down: UIKit asks where that text is, is told the
    /// whole terminal, paints over it, and drops it again when the word is
    /// committed. Holding the space bar opens the keyboard's trackpad and
    /// reaches the same stubs through the caret. Harmless — no selection is made
    /// and the characters arrive intact — but it looks exactly like an
    /// accidental select-all.
    ///
    /// **All three**, and that took two goes. Build 5 answered for the selection
    /// rects and the caret, and the flash came back unchanged: one wash of
    /// 0.43 s in the nineteen seconds filmed on the phone, over the terminal and
    /// nowhere else. Measured off that video it adds (0, +39, +72) to the black
    /// background — green to blue of 0.54, which is the system tint
    /// `rgb(0, 122, 255)` and not SwiftTerm's own teal `rgb(0, 166, 178)`. So it
    /// is UIKit painting, and `firstRect(for:)`, left alone the first time
    /// because it only places popovers, was the one still answering `bounds`.
    ///
    /// Nothing is given up by answering nothing. UIKit's document here is a
    /// scratch buffer of the few characters typed since the last reset, kept so
    /// autocorrect and dictation have something to work on; it is never on
    /// screen. The selection the user can see is SwiftTerm's own, painted by the
    /// terminal renderer in `selectedTextBackgroundColor`, and UIKit knows
    /// nothing about it.
    ///
    /// ## Why this is not an `override`
    ///
    /// All three are `public`, not `open`, and live in SwiftTerm's
    /// `extension TerminalView: UITextInput`, so the compiler refuses:
    /// *overriding non-open instance method outside of its defining module*.
    /// They are `@objc` — they must be, UIKit calls them by selector — so they
    /// are added to **this** class at runtime instead. Nothing of SwiftTerm's is
    /// swizzled: the class given a method is ours, the inherited implementation
    /// stays exactly where it is, and the selectors are public UIKit API, not
    /// private ones.
    private static let installedGeometry: Void = {
        let noRects: @convention(block) (SessionTerminalView, AnyObject) -> [UITextSelectionRect] = { _, _ in [] }
        install("selectionRectsForRange:", imp_implementationWithBlock(noRects))

        let cell: @convention(block) (SessionTerminalView, AnyObject) -> CGRect = { view, _ in view.cursorCell }
        install("caretRectForPosition:", imp_implementationWithBlock(cell))
        install("firstRectForRange:", imp_implementationWithBlock(cell))
    }()

    /// Builds a terminal with those answers in place. A factory rather than an
    /// `init`, because SwiftTerm's initialisers are `public` too and cannot be
    /// overridden either.
    static func make(frame: CGRect) -> SessionTerminalView {
        _ = installedGeometry
        let view = SessionTerminalView(frame: frame)
        // Off for good, and two things hang on it.
        //
        // SwiftTerm's single, double and triple taps send a click instead of
        // doing their own job whenever this is on and an application asks for
        // the mouse. Android never did that by default, and since 1.24.0 a tap
        // is a click only when the person asks for it — which is sent by
        // `TerminalTouchHandling`, not by SwiftTerm.
        //
        // And SwiftTerm drops the selection on every chunk it is fed while this
        // is on, so a shell repainting its prompt when the keyboard resizes the
        // window, or tmux redrawing its status line, took the selection away
        // before it could be copied — "nothing can be selected, outside tmux
        // too", reported on 14/09/2026. It used to be turned off only while
        // something was selected, for that reason.
        view.allowMouseReporting = false
        return view
    }

    /// Adds `imp` to this class under `name`, borrowing the inherited method's
    /// type encoding: writing one by hand for a `CGRect` return is exactly the
    /// kind of string nobody should be asked to proofread.
    ///
    /// If SwiftTerm ever stops answering the selector, the encoding cannot be
    /// read and nothing is installed — the flash comes back, rather than the app
    /// claiming a method whose shape it guessed.
    private static func install(_ name: String, _ imp: IMP) {
        let selector = NSSelectorFromString(name)
        guard let inherited = class_getInstanceMethod(self, selector),
              let types = method_getTypeEncoding(inherited) else {
            assertionFailure("SwiftTerm no longer answers \(name)")
            return
        }
        class_addMethod(self, selector, imp, types)
    }

    /// The cell the cursor sits on, in view coordinates — what `caretRect`
    /// should have been. The caret the user sees is SwiftTerm's own view, so
    /// this rect is only ever read by the system: by the floating cursor the
    /// space bar opens, and by whatever UIKit wants to place beside the caret.
    private var cursorCell: CGRect {
        let emulator = getTerminal()
        let rows = max(1, emulator.rows)
        let cols = max(1, emulator.cols)
        let size = CGSize(width: bounds.width / CGFloat(cols), height: bounds.height / CGFloat(rows))
        let cursor = emulator.getCursorLocation()
        return CGRect(
            origin: CGPoint(
                x: bounds.minX + CGFloat(cursor.x) * size.width,
                y: bounds.minY + CGFloat(cursor.y) * size.height
            ),
            size: size
        )
    }
}
