// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit

/// The terminal settings that act on the view rather than on the connection:
/// the double-tap action, inverted scrolling, the scrollback size, and
/// pinch-to-zoom — plus the swipe that scrolls inside tmux and other full-screen
/// apps. Counterpart of the Android `TerminalView`'s `GestureListener` and
/// `ScaleListener`.
///
/// Until 13/09/2026 the first three were offered in Settings, stored, carried in
/// backups — and read by nothing, and there was no pinch at all. It came to
/// light only because the website's user guide was being checked against the
/// code, sentence by sentence.
///
/// Each `apply` is cheap when nothing changed, because the screen calls them on
/// every pass of its body.
@MainActor
final class TerminalTouchHandling: NSObject {

    private weak var terminal: TerminalView?
    private let send: (Data) -> Void
    private let zoom: (CGFloat) -> Void

    private var appliedDoubleTap: AppPreferences.DoubleTapAction?
    private var appliedInvertedScroll: Bool?
    private var appliedScrollback: Int?

    private let invertedPan = UIPanGestureRecognizer()
    private let singleTap = UITapGestureRecognizer()
    private let wheelPan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let mouse = MousePointerRecognizer()

    /// A mouse wheel or a trackpad's two-finger scroll: scroll events, no
    /// touches. See ``handleScrollWheel(_:)``.
    private let scrollWheel = UIPanGestureRecognizer()
    private let hover = UIHoverGestureRecognizer()

    /// The cell the last movement report named, so that moving inside one
    /// cell says nothing: a pointer crossing a terminal sends tens of events a
    /// cell, and the far end needs none of them twice. Presses and releases
    /// are always sent. Android's `lastPointerCell`.
    private var lastPointerCell: (col: Int, row: Int)?

    /// The menu the long press puts up. Held here rather than made on demand:
    /// an interaction has to be attached to the view before it can present.
    private var editMenu: UIEditMenuInteraction!

    /// Points dragged but not yet worth a whole line. Carried across events,
    /// as Android's `scrollRemainderY` is, or a slow drag never moves at all.
    private var remainder: CGFloat = 0

    private var coast: CADisplayLink?
    private var coastVelocity: CGFloat = 0
    private var coastTimestamp: CFTimeInterval = 0

    /// Where the finger left the screen when the momentum is a wheel's, which
    /// keeps reporting at that cell. Nil when it scrolls the view.
    private var coastWheelPoint: CGPoint?

    private var pinchStartSize: CGFloat = 0

    /// Called when a tap on the terminal has been confirmed as a single one.
    ///
    /// The screen uses it to bring the auto-hiding title bar back (#19). Held
    /// here rather than reached for from the view because the recogniser is
    /// SwiftTerm's neighbour, and every other gesture on this view is arbitrated
    /// in this file.
    var onTap: (() -> Void)?

    /// Whether the session's tap-as-click switch is on and an application is
    /// asking for the mouse: both halves of Android's condition (`8efbaa3`).
    /// Asked at the moment of the tap.
    var divertsTap: () -> Bool = { false }

    /// SwiftTerm's own single tap, which raises the keyboard. Kept from
    /// beginning while a tap is a click, so the click is all that tap does.
    private weak var swiftTermTap: UITapGestureRecognizer?

    init(terminal: TerminalView, send: @escaping (Data) -> Void, zoom: @escaping (CGFloat) -> Void) {
        self.terminal = terminal
        self.send = send
        self.zoom = zoom
        super.init()

        invertedPan.addTarget(self, action: #selector(handleInvertedPan(_:)))
        invertedPan.maximumNumberOfTouches = 1
        invertedPan.isEnabled = false
        invertedPan.delegate = self
        terminal.addGestureRecognizer(invertedPan)

        wheelPan.addTarget(self, action: #selector(handleWheelPan(_:)))
        wheelPan.maximumNumberOfTouches = 1
        wheelPan.delegate = self
        terminal.addGestureRecognizer(wheelPan)
        // Both scrolling drags wait for the wheel to decline, which it does the
        // moment a swipe starts anywhere but in a full-screen app that asked for
        // the mouse. A swipe is never a scroll and a wheel at once.
        terminal.panGestureRecognizer.require(toFail: wheelPan)
        invertedPan.require(toFail: wheelPan)

        for longPress in Self.longPressRecognizers(on: terminal) {
            longPress.addTarget(self, action: #selector(handleLongPress(_:)))
        }

        pinch.addTarget(self, action: #selector(handlePinch(_:)))
        terminal.addGestureRecognizer(pinch)

        editMenu = UIEditMenuInteraction(delegate: self)
        terminal.addInteraction(editMenu)

        // A tap of our own rather than a target on SwiftTerm's, because what
        // matters here is the *confirmation*: with the double tap bound to Tab,
        // a handler that ran on the first half of one would flash the title bar
        // on every completion. Android hangs the same callback on
        // `onSingleTapConfirmed` for exactly that reason. Waiting for the two-
        // tap recogniser to fail is what buys the confirmation, and it is a
        // promise we can only make about a recogniser we own.
        //
        // It takes nothing away from the view: `cancelsTouchesInView` off and
        // simultaneous recognition allowed, so SwiftTerm's own tap still raises
        // the keyboard. During a selection it does not begin at all — see
        // `gestureRecognizerShouldBegin` — which is Android's rule too, where a
        // tap in selection mode means "dismiss the selection".
        if let tap = Self.swiftTermSingleTap(on: terminal) {
            tap.delegate = self
            swiftTermTap = tap
        }

        // A real mouse or trackpad, before the taps can have it. See
        // `MousePointerRecognizer`.
        mouse.wantsPointer = { [weak self] in self?.pointerReports() ?? false }
        mouse.report = { [weak self] kind, button, point, modifiers in
            self?.reportPointer(kind, button: button, at: point, modifiers: modifiers)
        }
        mouse.cancelsTouchesInView = true
        mouse.delegate = self
        terminal.addGestureRecognizer(mouse)

        // The wheel of a real mouse, and a trackpad's two-finger scroll, to an
        // application that scrolls itself — by the same rule as a finger's
        // swipe. Otherwise it fails at once and the scroll view scrolls our
        // own history, as it always did. Android's `onGenericMotionEvent`.
        scrollWheel.addTarget(self, action: #selector(handleScrollWheel(_:)))
        scrollWheel.allowedScrollTypesMask = .all
        scrollWheel.allowedTouchTypes = []
        scrollWheel.delegate = self
        terminal.addGestureRecognizer(scrollWheel)
        terminal.panGestureRecognizer.require(toFail: scrollWheel)

        hover.addTarget(self, action: #selector(handleHover(_:)))
        hover.delegate = self
        terminal.addGestureRecognizer(hover)

        singleTap.addTarget(self, action: #selector(handleSingleTap(_:)))
        singleTap.cancelsTouchesInView = false
        singleTap.delaysTouchesEnded = false
        singleTap.delegate = self
        if let doubleTap = Self.doubleTapRecognizer(on: terminal) {
            singleTap.require(toFail: doubleTap)
            tapWaitsFor = doubleTap
        }
        terminal.addGestureRecognizer(singleTap)
    }

    /// The recogniser that reports a confirmed single tap.
    var tapRecognizer: UITapGestureRecognizer { singleTap }

    /// What that tap waits for before it counts as single.
    ///
    /// Recorded rather than inferred: UIKit offers no way to read a failure
    /// requirement back, and the `if let` that installs it would skip in
    /// silence if SwiftTerm ever stopped shipping a two-tap recogniser. Then
    /// the title bar would start flashing on the first half of every Tab, and
    /// nothing would say why.
    private(set) var tapWaitsFor: UIGestureRecognizer?

    @objc private func handleSingleTap(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        // A tap that went to the application is not also a request for the
        // title bar; the keyboard key beside the extra bar is what brings that
        // back while this is on. Android does the same in `onSingleTapConfirmed`.
        if let terminal, tapIsAClick() {
            Self.click(at: tap.location(in: terminal), in: terminal)
            return
        }
        onTap?()
    }

    // MARK: - A tap as a click

    /// Whether the tap happening now goes to the application.
    ///
    /// Android's `tapAsClick && reportsMouse`: the switch and an application
    /// asking, and not while a selection is up — there a tap dismisses it — nor
    /// while the view is scrolled back into the history, where the cell under
    /// the finger is not the cell the far end believes is there.
    func tapIsAClick() -> Bool {
        divertsTap() && pointerReports()
    }

    /// Whether anything the pointer does goes to the application now: one is
    /// asking for the mouse, no selection is up, and the view is not scrolled
    /// back. Android's `reportsMouse`, which a real mouse needs and nothing
    /// else — no switch: a mouse is a mouse.
    func pointerReports() -> Bool {
        guard let terminal else { return false }
        if terminal.selectionActive { return false }
        if terminal.canScroll && terminal.scrollPosition < 1 { return false }
        return terminal.getTerminal().mouseMode != .off
    }

    private func reportPointer(
        _ kind: MousePointer.Kind, button: Int, at point: CGPoint, modifiers: UIKeyModifierFlags
    ) {
        guard let terminal else { return }
        let cell = Self.cell(at: point, in: terminal)
        if kind == .drag || kind == .hover {
            if let last = lastPointerCell, last == (cell.col, cell.row) { return }
        }
        lastPointerCell = (cell.col, cell.row)
        MousePointer.send(kind, button: button, cell: cell, modifiers: modifiers, to: terminal.getTerminal())
    }

    /// A pointer moving with no button down, which exists only for a real
    /// mouse or trackpad. `?1003` asks for it, and it is how a menu lights up
    /// under the pointer.
    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard let terminal, recognizer.state == .began || recognizer.state == .changed,
              pointerReports() else { return }
        reportPointer(.hover, button: 3, at: recognizer.location(in: terminal), modifiers: recognizer.modifierFlags)
    }

    /// The left button pressed and let go at the cell under `point`.
    ///
    /// Only a press in X10 mode, which has no releases. SwiftTerm's own tap
    /// sent only the release there, which an X10 application cannot read.
    static func click(at point: CGPoint, in terminal: TerminalView) {
        let emulator = terminal.getTerminal()
        let cell = Self.cell(at: point, in: terminal)
        for release in emulator.mouseMode == .x10 ? [false] : [false, true] {
            let flags = emulator.encodeButton(button: 0, release: release, shift: false, meta: false, control: false)
            emulator.sendEvent(buttonFlags: flags, x: cell.col, y: cell.row, pixelX: cell.x, pixelY: cell.y)
        }
    }

    /// The cell under a point in the view, clamped to the screen, and the point
    /// itself in pixels from the top left — the view is a scroll view, so its
    /// bounds carry the offset.
    static func cell(at point: CGPoint, in terminal: TerminalView) -> (col: Int, row: Int, x: Int, y: Int) {
        let emulator = terminal.getTerminal()
        let rows = max(1, emulator.rows)
        let cols = max(1, emulator.cols)
        let x = point.x - terminal.bounds.minX
        let y = point.y - terminal.bounds.minY
        let col = min(max(0, Int(x / (terminal.bounds.width / CGFloat(cols)))), cols - 1)
        let row = min(max(0, Int(y / (terminal.bounds.height / CGFloat(rows)))), rows - 1)
        return (col, row, Int(x), Int(y))
    }

    /// SwiftTerm's one-tap recogniser: the tap that raises the keyboard.
    static func swiftTermSingleTap(on terminal: TerminalView) -> UITapGestureRecognizer? {
        terminal.gestureRecognizers?
            .compactMap { $0 as? UITapGestureRecognizer }
            .first { $0.numberOfTapsRequired == 1 && $0.numberOfTouchesRequired == 1 }
    }

    // MARK: - Double tap

    /// SwiftTerm's handler for its own double-tap, which selects a word.
    ///
    /// `@objc` but internal to SwiftTerm, so it can only be named by string.
    /// `TerminalTouchSettingsTests` pins that it still exists: if an update
    /// renames it, the test fails rather than the gesture quietly doing nothing.
    static let swiftTermDoubleTap = Selector(("doubleTap:"))

    /// The two-tap recogniser SwiftTerm installs. Reused rather than competing
    /// with a second one: its failure requirements — a single tap waits for it,
    /// and it waits for a triple tap — are exactly what a double tap needs, and
    /// a recogniser of our own would have none of them.
    static func doubleTapRecognizer(on terminal: TerminalView) -> UITapGestureRecognizer? {
        terminal.gestureRecognizers?
            .compactMap { $0 as? UITapGestureRecognizer }
            .first { $0.numberOfTapsRequired == 2 }
    }

    /// Hands the double tap to the shell, or back to SwiftTerm's word selection.
    ///
    /// Android sends nothing by default and selects nothing either; iOS keeps
    /// SwiftTerm's selection when the setting is off, since that is what the
    /// gesture already meant there and taking it away would buy nothing.
    func apply(doubleTap action: AppPreferences.DoubleTapAction) {
        guard action != appliedDoubleTap, let terminal,
              let recognizer = Self.doubleTapRecognizer(on: terminal) else { return }
        appliedDoubleTap = action

        let ownsSwiftTermHandler = terminal.responds(to: Self.swiftTermDoubleTap)
        recognizer.removeTarget(self, action: #selector(handleDoubleTap(_:)))
        recognizer.removeTarget(self, action: #selector(handleDoubleTapMenu(_:)))
        if ownsSwiftTermHandler {
            recognizer.removeTarget(terminal, action: Self.swiftTermDoubleTap)
        }

        if action == .none {
            if ownsSwiftTermHandler {
                recognizer.addTarget(terminal, action: Self.swiftTermDoubleTap)
                // SwiftTerm selects the word and then asks the menu that no
                // longer appears; the same defect as the long press, through the
                // other door. Without this a double tap leaves a selection with
                // no way to copy it.
                recognizer.addTarget(self, action: #selector(handleDoubleTapMenu(_:)))
            }
        } else {
            recognizer.addTarget(self, action: #selector(handleDoubleTap(_:)))
        }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, let terminal,
              let bytes = appliedDoubleTap?.bytes else { return }
        // Back to the live prompt first, as Android's `emitInput` does: a Tab
        // sent while reading old output would complete something out of sight.
        terminal.scrollTo(row: .max)
        send(bytes)
    }

    /// The menu for the word SwiftTerm's own double tap has just selected.
    @objc private func handleDoubleTapMenu(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, let terminal else { return }
        let point = tap.location(in: terminal)
        DispatchQueue.main.async { [weak self] in self?.presentMenu(at: point) }
    }

    // MARK: - Long press

    /// Every long-press recogniser on the view, SwiftTerm's among them.
    ///
    /// All of them rather than the first: picking the first on 14/09/2026 hung
    /// the handler on some other one and it never ran. Being on a stray one
    /// costs nothing, because `select(_:)` does nothing unless SwiftTerm's own
    /// long press has just recorded a position.
    static func longPressRecognizers(on terminal: TerminalView) -> [UILongPressGestureRecognizer] {
        (terminal.gestureRecognizers ?? []).compactMap { $0 as? UILongPressGestureRecognizer }
    }

    /// Selects straight away and puts the menu up, as Android does.
    ///
    /// Two defects, a fortnight apart, both land here.
    ///
    /// SwiftTerm's long press only opens the edit menu, and a selection begins
    /// from its Select item — a step nobody looks for, which on the phone read
    /// as "the copy and paste menu comes up, but nothing can be selected"
    /// (14/09/2026). This chooses that item for the user: SwiftTerm's own
    /// handler has just recorded where the finger is, and `select(_:)` selects
    /// the word there.
    ///
    /// Then, on 26/09/2026, the menu itself stopped appearing — on the iOS 26.5
    /// simulator nothing came up at all, and with no menu there is no way to
    /// copy. SwiftTerm still asks `UIMenuController`, deprecated since iOS 16,
    /// and on this system it shows nothing: traced on the simulator, the long
    /// press fires and the selection is made (`selectionActive` is true), and
    /// the menu is simply absent from the hierarchy. `UIEditMenuInteraction`,
    /// its replacement, is asked here instead, with the two items this app
    /// needs — see the delegate at the foot of this file for why they are ours
    /// and not the system's.
    @objc private func handleLongPress(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, let terminal else { return }
        let point = press.location(in: terminal)
        // On the next turn, so SwiftTerm's handler for the same recogniser has
        // run whichever of the two targets is called first: it is the one that
        // records the position `select(_:)` reads, and that takes first
        // responder, without which the menu would have no actions to offer.
        DispatchQueue.main.async { [weak self] in
            guard let self, let terminal = self.terminal else { return }
            if !terminal.selectionActive {
                terminal.select(nil)
            }
            guard terminal.selectionActive else { return }
            // One turn later again: `select(_:)` schedules SwiftTerm's own
            // attempt at `UIMenuController`, and presenting over the top of it
            // while it runs took the whole automation session down with it.
            DispatchQueue.main.async { self.presentMenu(at: point) }
        }
    }

    /// Puts the edit menu up at `point`, in the terminal's coordinates.
    private func presentMenu(at point: CGPoint) {
        guard terminal?.selectionActive == true else { return }
        editMenu.dismissMenu()
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    // MARK: - Scrollback

    func apply(scrollback lines: Int) {
        guard lines != appliedScrollback, let terminal else { return }
        appliedScrollback = lines
        terminal.getTerminal().changeScrollback(lines)
    }

    // MARK: - Inverted scrolling

    /// Replaces the scroll view's own drag with one that moves the other way.
    ///
    /// Not done by adjusting `contentOffset` from a gesture of our own:
    /// SwiftTerm only treats an offset change as the user reading back while its
    /// scroll view is *tracking*, so an offset set from outside is taken for a
    /// layout change and snapped back to the live output on the next line that
    /// arrives. `scrollUp` and `scrollDown` go through `scrollTo(row:)`, which
    /// sets that state itself — and they move in whole lines, which is how
    /// Android scrolls too.
    func apply(invertedScroll: Bool) {
        guard invertedScroll != appliedInvertedScroll, let terminal else { return }
        appliedInvertedScroll = invertedScroll
        terminal.isScrollEnabled = !invertedScroll
        invertedPan.isEnabled = invertedScroll
        if !invertedScroll { stopCoasting() }
    }

    @objc private func handleInvertedPan(_ pan: UIPanGestureRecognizer) {
        guard let terminal else { return }
        switch pan.state {
        case .began:
            stopCoasting()
            remainder = 0
        case .changed:
            let dy = pan.translation(in: terminal).y
            pan.setTranslation(.zero, in: terminal)
            scroll(byPoints: dy, in: terminal)
        case .ended:
            startCoasting(velocity: pan.velocity(in: terminal).y)
        default:
            break
        }
    }

    /// Positive lines move toward newer output. With the scroll inverted, a
    /// finger moving down (positive `dy`) is exactly that — "swipe up to see
    /// older output", as the setting's subtitle puts it.
    static func wholeLines(accumulated: CGFloat, cellHeight: CGFloat) -> (lines: Int, remainder: CGFloat) {
        guard cellHeight > 0 else { return (0, accumulated) }
        let lines = Int(accumulated / cellHeight)
        return (lines, accumulated - CGFloat(lines) * cellHeight)
    }

    private func scroll(byPoints dy: CGFloat, in terminal: TerminalView) {
        let rows = max(1, terminal.getTerminal().rows)
        let step = Self.wholeLines(accumulated: remainder + dy, cellHeight: terminal.bounds.height / CGFloat(rows))
        remainder = step.remainder
        if step.lines > 0 {
            terminal.scrollDown(lines: step.lines)
        } else if step.lines < 0 {
            terminal.scrollUp(lines: -step.lines)
        }
    }

    // MARK: - Scrolling inside full-screen apps

    /// Whether a swipe goes to the remote app as wheel notches instead of
    /// scrolling the view. Android's `reportsWheel`, condition for condition.
    ///
    /// Only on the alternate screen: on the main screen there is real history
    /// above the prompt, and scrolling it here is what the finger is after.
    /// The alternate screen has none — SwiftTerm gives it no scrollback — so
    /// there the swipe is better spent on the app, which scrolls itself; in
    /// tmux that is its own history rather than the shell underneath. And only
    /// once the app has asked for mouse events, or the notches mean nothing.
    ///
    /// **Or when the screen is the far side's**, which is mosh, and the second
    /// half of Android's `wheelBelongsToApplication`. Mosh keeps the terminal on
    /// the server and sends what it looks like, so `?1049h` is handled over
    /// there and never reaches us: the alternate screen here is never entered,
    /// and without this a swipe in tmux over mosh scrolled our own scrollback
    /// instead of reaching tmux. Mouse reporting *is* forwarded, so it is still
    /// the app asking for the wheel that decides.
    static func reportsWheel(_ terminal: Terminal, screenIsSynchronised: Bool = false) -> Bool {
        terminal.mouseMode != .off && (terminal.isCurrentBufferAlternate || screenIsSynchronised)
    }

    /// Set by the session once it knows its transport. See ``reportsWheel(_:screenIsSynchronised:)``.
    var screenIsSynchronised = false

    /// The wheel button for a drag of `lines`, positive being a finger moving
    /// down. Unless inverted, that reads older output, as the main screen's
    /// scroll does: wheel up, button 4. Down is 5.
    static func wheelButton(lines: Int, inverted: Bool) -> Int {
        (lines > 0) != inverted ? 4 : 5
    }

    /// Momentum for a reported wheel, relative to the view's own. Android found
    /// a full-strength flick overshooting: the view does not move, so there is
    /// no moving content to judge the speed by, and even a gentle one ran away.
    static let wheelCoastDamping: CGFloat = 0.7

    /// Scroll events from a mouse wheel or a trackpad, for an application.
    ///
    /// No momentum of our own: a trackpad's scroll already carries the
    /// system's, and a wheel has none. Notches are lines of travel, as for a
    /// finger, at the cell under the pointer.
    @objc private func handleScrollWheel(_ pan: UIPanGestureRecognizer) {
        guard let terminal else { return }
        switch pan.state {
        case .began:
            stopCoasting()
            remainder = 0
        case .changed:
            let dy = pan.translation(in: terminal).y
            pan.setTranslation(.zero, in: terminal)
            wheel(byPoints: dy, at: pan.location(in: terminal), in: terminal, followsInversion: false)
        default:
            remainder = 0
        }
    }

    @objc private func handleWheelPan(_ pan: UIPanGestureRecognizer) {
        guard let terminal else { return }
        switch pan.state {
        case .began:
            stopCoasting()
            remainder = 0
        case .changed:
            let dy = pan.translation(in: terminal).y
            pan.setTranslation(.zero, in: terminal)
            wheel(byPoints: dy, at: pan.location(in: terminal), in: terminal, followsInversion: true)
        case .ended:
            startCoasting(
                velocity: pan.velocity(in: terminal).y * Self.wheelCoastDamping,
                wheelAt: pan.location(in: terminal)
            )
        default:
            break
        }
    }

    /// One notch per line of travel, at the cell under the finger — the cell is
    /// what tells tmux which pane to scroll. One per line because tmux moves
    /// about a line per notch, and Android's coarser first ratio made a long
    /// swipe crawl.
    ///
    /// `followsInversion` is for a finger. The inverted-scroll setting is
    /// about which way a finger drags; a wheel has its own convention, set by
    /// the system, and Android leaves it alone too.
    private func wheel(
        byPoints dy: CGFloat, at point: CGPoint, in terminal: TerminalView, followsInversion: Bool
    ) {
        let emulator = terminal.getTerminal()
        // The app may have left the alternate screen, or dropped the mouse,
        // while a flick was still coasting.
        guard Self.reportsWheel(emulator, screenIsSynchronised: screenIsSynchronised) else {
            stopCoasting()
            return
        }

        let rows = max(1, emulator.rows)
        let cols = max(1, emulator.cols)
        let cellHeight = terminal.bounds.height / CGFloat(rows)
        let step = Self.wholeLines(accumulated: remainder + dy, cellHeight: cellHeight)
        remainder = step.remainder
        guard step.lines != 0 else { return }

        // The view is a scroll view, so the location includes its offset.
        let x = point.x - terminal.bounds.minX
        let y = point.y - terminal.bounds.minY
        let col = min(max(0, Int(x / (terminal.bounds.width / CGFloat(cols)))), cols - 1)
        let row = min(max(0, Int(y / cellHeight)), rows - 1)
        let flags = emulator.encodeButton(
            button: Self.wheelButton(lines: step.lines, inverted: followsInversion && (appliedInvertedScroll ?? false)),
            release: false, shift: false, meta: false, control: false
        )
        for _ in 0..<abs(step.lines) {
            // Pixel coordinates in points, as SwiftTerm's own mouse events do.
            emulator.sendEvent(buttonFlags: flags, x: col, y: row, pixelX: Int(x), pixelY: Int(y))
        }
    }

    // MARK: Momentum

    /// Below this, in points per second, a lifted finger just stops.
    static let minimumCoastSpeed: CGFloat = 40

    /// The speed after `interval` seconds of coasting, at the rate a
    /// `UIScrollView` decelerates, so the inverted scroll does not feel heavier
    /// or slipperier than the ordinary one beside it.
    static func decayed(_ velocity: CGFloat, over interval: CFTimeInterval) -> CGFloat {
        let perMillisecond = Double(UIScrollView.DecelerationRate.normal.rawValue)
        return velocity * CGFloat(pow(perMillisecond, interval * 1000))
    }

    private func startCoasting(velocity: CGFloat, wheelAt point: CGPoint? = nil) {
        stopCoasting()
        guard abs(velocity) >= Self.minimumCoastSpeed else { return }
        coastVelocity = velocity
        coastWheelPoint = point
        coastTimestamp = 0
        let link = CADisplayLink(target: self, selector: #selector(coastStep(_:)))
        link.add(to: .main, forMode: .common)
        coast = link
    }

    @objc private func coastStep(_ link: CADisplayLink) {
        guard let terminal else {
            stopCoasting()
            return
        }
        if coastTimestamp == 0 {
            coastTimestamp = link.timestamp
            return
        }
        let interval = link.timestamp - coastTimestamp
        coastTimestamp = link.timestamp

        let travel = coastVelocity * CGFloat(interval)
        if let point = coastWheelPoint {
            wheel(byPoints: travel, at: point, in: terminal, followsInversion: true)
        } else {
            scroll(byPoints: travel, in: terminal)
        }
        guard coast != nil else { return }
        coastVelocity = Self.decayed(coastVelocity, over: interval)
        if abs(coastVelocity) < Self.minimumCoastSpeed {
            stopCoasting()
        }
    }

    /// Also what breaks the display link's hold on this object: it retains its
    /// target until invalidated.
    private func stopCoasting() {
        coast?.invalidate()
        coast = nil
    }

    // MARK: - Pinch to zoom

    /// The size a pinch that started at `start` asks for: whole points, inside
    /// the same bounds as the Settings stepper.
    ///
    /// Whole points because every change of font makes SwiftTerm re-measure the
    /// grid and the server hear about a new window size; a pinch passing through
    /// every fraction would send dozens of them.
    static func zoomedSize(from start: CGFloat, scale: CGFloat) -> CGFloat {
        let wanted = (start * scale).rounded()
        let lower = CGFloat(AppPreferences.Limits.minTerminalFontSize)
        let upper = CGFloat(AppPreferences.Limits.maxTerminalFontSize)
        return min(max(wanted, lower), upper)
    }

    @objc private func handlePinch(_ pinch: UIPinchGestureRecognizer) {
        guard let terminal else { return }
        switch pinch.state {
        case .began:
            pinchStartSize = terminal.font.pointSize
        case .changed:
            let size = Self.zoomedSize(from: pinchStartSize, scale: pinch.scale)
            if size != terminal.font.pointSize {
                zoom(size)
            }
        default:
            break
        }
    }
}

extension TerminalTouchHandling: UIGestureRecognizerDelegate {

    /// The wheel declines every swipe it should not take, which is what lets
    /// the scrolling drags waiting on it go ahead. A selection in progress keeps
    /// its gestures, as on Android: neither drag starts while one is up, the
    /// same rule `SessionTerminalView` applies to the scroll view's own pan.
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let terminal else { return false }
        // Decided in the recogniser itself, at the press, and the hover only
        // ever listens.
        if recognizer === mouse || recognizer === hover { return true }
        // SwiftTerm's own tap keeps its job — the keyboard, dismissing a
        // selection — unless this tap is a click, which ours sends.
        if recognizer === swiftTermTap { return !tapIsAClick() }
        if terminal.selectionActive { return false }
        if recognizer === wheelPan || recognizer === scrollWheel {
            return Self.reportsWheel(terminal.getTerminal(), screenIsSynchronised: screenIsSynchronised)
        }
        return true
    }

    /// Always yes for ``singleTap`` and the hover, always no for the pointer.
    ///
    /// Two tap recognisers that both want one tap are rivals by default: the
    /// first to recognise cancels the other. Ours must not be the one that
    /// wins, because the tap SwiftTerm installs is what raises the keyboard.
    /// Every other pairing is left to the arbitration the rest of this file
    /// sets up by hand.
    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        // The hover listens beside everything, SwiftTerm's own link hover
        // included. The pointer's press stops everything else: a click the
        // application has had is not also a tap.
        if recognizer === hover || other === hover { return true }
        if recognizer === mouse || other === mouse { return false }
        return recognizer === singleTap || other === singleTap
    }
}

extension TerminalTouchHandling: UIEditMenuInteractionDelegate {

    /// Copy and Paste, and nothing else.
    ///
    /// Deliberately not the system's suggested actions. Left to itself UIKit
    /// fills an edit menu from the responder chain — Writing Tools, Translate,
    /// Look Up — and every one of those interrogates the `UITextInput` the
    /// terminal only pretends to be. SwiftTerm already carries a defensive fix
    /// for Writing Tools handing it text ranges it never made, and the first
    /// attempt here, with the suggested actions, killed the automation session
    /// the moment the menu went up. Two items we implement ourselves ask the
    /// terminal nothing it cannot answer.
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        var items: [UIMenuElement] = []
        if terminal?.selectionActive == true {
            items.append(UIAction(title: String(localized: .actionCopy)) { [weak self] _ in
                self?.terminal?.copy(nil)
            })
        }
        if UIPasteboard.general.hasStrings {
            items.append(UIAction(title: String(localized: .extraKeyActionPaste)) { [weak self] _ in
                self?.terminal?.paste(nil)
            })
        }
        return items.isEmpty ? nil : UIMenu(children: items)
    }
}

extension AppPreferences.DoubleTapAction {

    /// What the gesture types. One Tab completes; two in a row make readline
    /// list the candidates. The same bytes Android sends.
    var bytes: Data? {
        switch self {
        case .none: nil
        case .tab: Data([0x09])
        case .tabTwice: Data([0x09, 0x09])
        }
    }
}
