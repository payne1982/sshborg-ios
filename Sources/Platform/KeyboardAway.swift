// SPDX-License-Identifier: GPL-3.0-or-later

import UIKit
import SwiftTerm

/// Puts the keyboard away when the lock asks to be unlocked over a field that
/// has it. Called from ``AppLock/didBecomeActive()`` once the absence is known
/// to have been long enough, and not when the cover first goes up: that happens
/// every time the app is merely inactive.
///
/// The cover is drawn over the app, not instead of it, so whatever had the
/// keyboard underneath still has it: a host being edited, a rename in the file
/// browser. Over the biometric cover that is a keyboard with nothing to type
/// into, and with its suggestion strip, which can show words from what was
/// being typed. Android found the same on a tablet and fixed it in `5d7b4ad`,
/// once for every screen rather than screen by screen; this is the same idea.
///
/// The terminal is left alone. It puts its own keyboard away when the app
/// locks, and remembers whether it had one so that it can give it back after
/// (see `TerminalScreen`). Resigning it here first would make it remember "no
/// keyboard", depending only on which of the two SwiftUI ran first.
///
/// The PIN and passphrase cover does not need this. The PIN keypad takes first
/// responder for a hardware keyboard, which takes the keyboard from whatever
/// had it, and the passphrase field takes the keyboard for itself, which is
/// how one gets in there.
@MainActor
enum KeyboardAway {

    static func putAwayUnlessTheTerminalHasIt() {
        guard let responder = UIResponder.current, !(responder is TerminalView) else { return }
        responder.resignFirstResponder()
    }
}

@MainActor
private extension UIResponder {

    static weak var found: UIResponder?

    /// The first responder, found by asking the responder chain to deliver an
    /// action to whoever is first. UIKit has no public getter for it.
    static var current: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(recordAsFound), to: nil, from: nil, for: nil)
        return found
    }

    @objc func recordAsFound() {
        UIResponder.found = self
    }
}
