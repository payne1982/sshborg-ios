// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Perception
import SwiftUI
import UIKit

/// Whether the app is showing its contents or hiding them behind an
/// authentication gate. Counterpart of what Android's `MainActivity` does in
/// `onStart`/`onStop`.
///
/// The three pieces are the same as there, and each earns its place:
///
/// - **A cover on the way out**, so hosts and open shells are not sitting on
///   screen when the app comes back, nor in the app switcher's snapshot of it.
///   iOS takes that snapshot as the app leaves the foreground, which is why the
///   cover goes up on `inactive` rather than waiting for `background`.
/// - **A timeout**, so glancing at a notification and coming straight back does
///   not mean authenticating again. It runs from the moment the app was left —
///   or from the unlock, when that came later — which is what Android's
///   `lastAuthTime` now measures too.
/// - **The prompt itself**, once the timeout has passed.
///
/// One place where the platforms cannot agree: Android calls `finish()` when
/// authentication fails, closing the app. An iOS app cannot close itself — the
/// guidelines forbid it and there is no API — so a refusal leaves the cover up
/// with a button to try again, which is also kinder to someone whose face simply
/// was not recognised.
@MainActor
@Perceptible
final class AppLock {

    /// True while the contents must not be shown.
    private(set) var isLocked: Bool

    /// True while the system's own authentication UI is up.
    ///
    /// It has to be tracked because that UI makes the app inactive, which would
    /// otherwise raise the cover, come back active, and ask again — the loop
    /// Android guards with its own `isAuthenticating` flag, for the same reason.
    @PerceptionIgnored private var isAuthenticating = false

    /// When the timeout last started running: the moment the user got in, and
    /// then the moment an unlocked app was left. `nil` means never, so a cold
    /// launch always asks however short the timeout is.
    ///
    /// Counting from the unlock alone was wrong, and Android fixed the same
    /// thing on 19/09/2026: after working in the app for longer than the
    /// timeout, *any* brief trip out — the file picker for an upload, opening a
    /// download — asked again on return, while the same trip taken right after
    /// unlocking did not. Only an app that was actually unlocked restamps it, so
    /// walking away from the cover and coming back still asks.
    @PerceptionIgnored private var lastAuthenticated: Date?

    /// Whether the prompt has already been raised for the cover currently up.
    ///
    /// A refusal must not be answered by asking again immediately: that is a
    /// loop the user cannot leave, since every dismissal makes the app active
    /// once more. After one refusal the cover stays with its own button, and
    /// asking again is the user's move.
    @PerceptionIgnored private var hasAskedSinceLocking = false

    @PerceptionIgnored private let preferences: AppPreferences

    /// Kept only so it can be removed; never read.
    @PerceptionIgnored private var resignObserver: NSObjectProtocol?

    /// How to ask, and whether asking is possible at all.
    ///
    /// Injected rather than called directly so the sequencing here — what
    /// happens on a refusal, on a return while already open, on a cold launch —
    /// can be tested. None of that involves a face, and all of it is where the
    /// mistakes have been. Adding test-only hooks to the class instead would put
    /// a way past the lock inside the lock.
    @PerceptionIgnored private let ask: (AppPreferences.LockMode) async -> Bool
    @PerceptionIgnored private let isAuthenticationPossible: () -> Bool

    /// The clock the timeout is measured on. Injected for the same reason as
    /// ``ask``: a test cannot wait fifteen minutes to find out whether an
    /// absence was long enough, and the arithmetic is where the mistakes are.
    @PerceptionIgnored private let now: () -> Date

    /// The app's own PIN or passphrase, when that is the lock.
    @PerceptionIgnored let secret: AppLockSecret

    init(
        preferences: AppPreferences,
        ask: @escaping (AppPreferences.LockMode) async -> Bool = { mode in
            await BiometricLock.authenticate(
                reason: String(localized: .biometricPromptSubtitle),
                mode: mode
            )
        },
        isAuthenticationPossible: @escaping () -> Bool = BiometricLock.canAuthenticate,
        center: NotificationCenter = .default,
        now: @escaping () -> Date = Date.init,
        secret: AppLockSecret = AppLockSecret()
    ) {
        self.preferences = preferences
        self.ask = ask
        self.isAuthenticationPossible = isAuthenticationPossible
        self.now = now
        self.secret = secret
        #if DEBUG
        // The PIN UI test sets a real secret in this simulator's preferences;
        // a run that failed halfway must not leave the next one facing a lock it
        // cannot open. `#if DEBUG`, like the hook beside it: nothing shipped
        // can be asked to forget its lock.
        if ProcessInfo.processInfo.arguments.contains("-SSHBorgResetLockSecret") {
            secret.clear()
            preferences.lockMode = .none
        }
        #endif
        // Locked from the very first frame when the lock is on, rather than
        // showing the host list and covering it a moment later.
        self.isLocked = Self.shouldLock(preferences, isAuthenticationPossible, secret)

        // The cover is also raised straight from UIKit, and not only from the
        // scene phase the app watches.
        //
        // Reported from the device on 03/09/2026: leaving the app sometimes
        // showed the host list for a moment before the cover arrived. SwiftUI's
        // `scenePhase` is delivered through its own state propagation, so the
        // cover needs a render pass that is not guaranteed to happen before iOS
        // takes the app-switcher snapshot. `willResignActiveNotification` is
        // delivered synchronously during the transition, which is as early as
        // this can be asked for.
        //
        // Both paths call the same method and it only ever sets a flag to true,
        // so arriving twice costs nothing. Deliberately *added to* the scene
        // phase rather than replacing it: two independent ways to raise a
        // privacy cover is the right number, and only one way to lower it.
        //
        // ⚠️ Nothing here can leave a cover stuck. The state is the same Bool
        // the rest of the class owns, and `didBecomeActive` clears it; this adds
        // no window and no view of its own. See the note there.
        resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.willResignActive() }
        }
    }

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    /// One line per transition, in debug builds only.
    ///
    /// Android logs the same decisions under the tag `AppLock`, for the same
    /// reason: what the lock does depends on callbacks nobody can single-step,
    /// and the only way to find out whether a trip to a system picker even
    /// reaches this class is to watch it happen. Read it back with
    ///
    ///     xcrun simctl spawn <udid> log show --last 2m \
    ///         --predicate 'process == "SSHBorg"' | grep AppLock
    ///
    /// `#if DEBUG`: a shipped app says nothing about its lock.
    private static func trace(_ message: @autoclosure () -> String) {
        #if DEBUG
        NSLog("AppLock: %@", message())
        #endif
    }

    /// Whether the gate can be raised at all.
    ///
    /// A lock nobody can open is not security, it is a brick. If the device has
    /// neither a biometric enrolled nor a passcode set — someone removed both
    /// after switching this on, or it is a bare simulator — then a cover would
    /// go up over a prompt that can only ever fail, and the app would be shut
    /// against its owner with no way in. Android reaches the same dead end from
    /// the other side: its `authenticate` fails and it calls `finish()`, so the
    /// app closes every time it is opened.
    ///
    /// The hosts are still protected by the device's own encryption at rest,
    /// which is the protection that was there before this feature existed.
    private static func shouldLock(
        _ preferences: AppPreferences,
        _ isAuthenticationPossible: () -> Bool,
        _ secret: AppLockSecret
    ) -> Bool {
        #if DEBUG
        // UI tests drive the app with a finger, and no finger can answer Face
        // ID. Without this every screen behind the gate is untestable, and
        // leaving the lock off on the test simulator instead only works until
        // someone turns it on to test the lock itself.
        //
        // `#if DEBUG` on purpose: a launch argument that unlocks the app must
        // not exist in anything shipped.
        if ProcessInfo.processInfo.arguments.contains("-SSHBorgDisableLock") { return false }
        #endif

        switch preferences.lockMode {
        case .none:
            return false
        // Needs nothing of the device, which is the point of it — only that a
        // secret has actually been set. A mode restored without one (it is not
        // in the backup) locks nothing rather than locking the owner out.
        case .secret:
            return secret.isConfigured
        case .biometric, .device:
            return isAuthenticationPossible()
        }
    }

    private var shouldLock: Bool {
        Self.shouldLock(preferences, isAuthenticationPossible, secret)
    }

    /// Whether the cover asks for the app's own secret rather than the system's
    /// prompt.
    var asksForSecret: Bool { preferences.lockMode == .secret }

    /// The app is going away. Covers up unless the system prompt is what took
    /// the foreground.
    func willResignActive() {
        Self.trace("willResignActive locked=\(isLocked) authenticating=\(isAuthenticating) shouldLock=\(shouldLock)")
        guard shouldLock, !isAuthenticating else { return }

        // Leaving an unlocked app is where the timeout starts counting. Not
        // leaving a locked one: that stamp would be a way of waiting out the
        // prompt by backing out of it and returning.
        if !isLocked {
            lastAuthenticated = now()
        }

        // Only re-lock once the timeout has expired... except there is no way to
        // know the future here, so the cover goes up immediately and
        // `didBecomeActive` decides whether it was a real absence. Covering is
        // free; showing credentials to whoever picks the phone up is not.
        isLocked = true
        hasAskedSinceLocking = false
    }

    /// The app is back. Lets it through when the lock is off or the absence was
    /// short, and asks otherwise.
    func didBecomeActive() async {
        Self.trace("didBecomeActive locked=\(isLocked) authenticating=\(isAuthenticating) shouldLock=\(shouldLock)")
        guard shouldLock else {
            isLocked = false
            return
        }
        // Nothing to unlock. This is the case that mattered: the system's own
        // prompt makes the app inactive while it is up and active again when it
        // goes, and that second transition arrives *after* `authenticate()` has
        // returned — so `isAuthenticating` is already false and no longer
        // guards it. Asking "is the cover even up?" does, and says what this is
        // for besides: unlocking what is locked.
        //
        // Without it one arrival raised two prompts, which the tests pin down.
        // Android never meets this because its callbacks arrive while its own
        // call is still suspended.
        //
        // ⚠️ It was found chasing a report of a Face ID panel lingering after a
        // successful unlock, but the two were never firmly linked: a second
        // prompt is indistinguishable from a first that has not faded, and on
        // retesting the panel went away by itself after about a second. The
        // re-entrancy is real and fixed; do not read the symptom into it.
        guard isLocked, !isAuthenticating else { return }

        // Against the moment the app was left, not the moment it was unlocked.
        if let lastAuthenticated,
           now().timeIntervalSince(lastAuthenticated) <= Double(preferences.lockTimeoutSeconds) {
            isLocked = false
            return
        }

        guard !hasAskedSinceLocking else { return }
        hasAskedSinceLocking = true
        // The app's own secret is typed into the cover; there is no system
        // prompt to raise, and the cover is already up.
        guard !asksForSecret else { return }
        // A real absence, and the system is about to ask: a keyboard a field
        // left up underneath goes now. Not when the cover first goes up, which
        // is every time the app is merely inactive — pulling down the
        // notifications while editing a host would close its keyboard each
        // time. See ``KeyboardAway``.
        KeyboardAway.putAwayUnlessTheTerminalHasIt()
        await authenticate()
    }

    /// Checks the app's own secret, and unlocks on a match.
    ///
    /// Counts a wrong answer and refuses to look at all during a lockout, as
    /// ``AppLockSecret/verify(_:)`` does; the cover shows what it says.
    func unlock(with typed: String) async -> AppLockSecret.Verdict {
        let verdict = await secret.verify(typed)
        if verdict == .accepted {
            lastAuthenticated = now()
            isLocked = false
        }
        return verdict
    }

    /// Asks, and unlocks on success. Safe to call again after a refusal, which
    /// is what the button on the cover does.
    func authenticate() async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let granted = await ask(preferences.lockMode)
        if granted {
            lastAuthenticated = now()
            isLocked = false
        }
    }

    /// Turning the lock off in Settings takes effect at once rather than at the
    /// next launch — otherwise the app stays locked behind a setting that says
    /// it is not.
    func lockModeChanged() {
        if !shouldLock {
            isLocked = false
        }
    }
}
