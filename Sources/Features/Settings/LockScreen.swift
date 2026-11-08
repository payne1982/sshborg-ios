// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// What is shown instead of the app while it is locked.
///
/// It does two jobs at once and they want opposite things. As a **privacy
/// cover** it has to be opaque and instant, hiding a host list that may be on
/// screen the moment the app is swiped away. As a **prompt** it has to explain
/// itself, since a blank screen with no way forward is indistinguishable from a
/// hung app.
///
/// So: opaque from the first frame, with the explanation and the button arriving
/// only once the system has finished asking. While the system's own sheet is up
/// there is nothing to say, and saying it anyway would put two prompts on screen
/// at once.
struct LockScreen: View {

    let biometryName: String
    let isAsking: Bool
    let onRetry: () -> Void

    /// Forces the way out to appear even if nothing ever says the asking is
    /// over.
    ///
    /// `isAsking` is set before the system prompt and cleared after it, so if
    /// that call never returns it is never cleared — and this view would sit
    /// there opaque, with no text and no button, indistinguishable from a hung
    /// app and with no way past it. A cover that cannot be dismissed is worse
    /// than no cover: it locks the owner out of their own hosts.
    ///
    /// Raised as a concern from the Android app on 03/09/2026, where covers
    /// were reported staying up by mistake. The rule taken from it: never show
    /// a wall without a guaranteed way through, and do not make that guarantee
    /// depend on the thing that might be stuck.
    @State private var hasWaitedForPrompt = false

    /// The system prompt takes about a second to appear and answer. Three is
    /// long enough not to race it and short enough not to feel hung.
    private static let promptGracePeriod = Duration.seconds(3)

    private var showsControls: Bool { !isAsking || hasWaitedForPrompt }

    var body: some View {
        ZStack {
            // Opaque, not a material: the whole point is that nothing behind it
            // shows through. The same lesson the terminal's prompts learned the
            // expensive way.
            Color(.systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)

                Text(.appName)
                    .font(.headline)

                if showsControls {
                    Text(.biometricPromptSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button(action: onRetry) {
                        Label(
                            String(localized: .iosUnlockWith)
                                .replacingOccurrences(of: "%1$@", with: biometryName),
                            systemImage: "faceid"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(32)
        }
        .task {
            try? await Task.sleep(for: Self.promptGracePeriod)
            hasWaitedForPrompt = true
        }
    }
}

/// The cover when the lock is the app's own PIN or passphrase.
///
/// Opaque from the first frame like the other one, but with nothing to wait
/// for: there is no system sheet in front of it.
///
/// **A PIN gets a keypad of its own**, Android's: three rows of digits, then
/// delete, nought and unlock, with dots above that grow as it is typed and an
/// eye that shows the digits. Not the system's number pad, which it was until
/// 1.4.0, for three reasons: an iPad ignores the request for a number pad and
/// shows the whole keyboard, letters and all, each of them a wasted attempt; the
/// number pad has no return key, so the way in was a button the keyboard could
/// cover on a small phone or in landscape; and with no keyboard there is
/// nothing to leave up over the cover. A hardware keyboard still types into it,
/// as on Android, through ``HardwareDigits``.
///
/// **A passphrase keeps the ordinary keyboard**, as on Android: typing is the
/// way in there, and return submits.
///
/// A wrong answer says so and empties the entry. Five of them in a row lock it
/// for thirty seconds, then a minute, then two, up to fifteen minutes —
/// Android's schedule — and the countdown is shown so the wait is not mistaken
/// for a broken button. The count survives the app being killed, because it is
/// kept with the secret and not in this view.
struct SecretLockScreen: View {

    let kind: AppLockSecret.Kind
    let lockoutRemaining: () -> Int
    let onSubmit: (String) async -> AppLockSecret.Verdict

    @State private var typed = ""
    @State private var message: String?
    @State private var waiting = 0
    @State private var isChecking = false
    @FocusState private var isFocused: Bool

    private var enabled: Bool { waiting == 0 && !isChecking }

    var body: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()

            switch kind {
            case .pin:
                // Side by side when the screen is wider than tall, as Android
                // does: in one column the bottom row of keys falls off a phone
                // held sideways.
                GeometryReader { space in
                    let landscape = space.size.width > space.size.height
                    Group {
                        if landscape {
                            HStack(spacing: 24) {
                                VStack(spacing: 16) {
                                    header
                                    dots
                                }
                                .frame(maxWidth: .infinity)
                                keypad
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            VStack(spacing: 0) {
                                header
                                dots.padding(.top, 20)
                                keypad.padding(.top, 24)
                            }
                        }
                    }
                    .frame(width: space.size.width, height: space.size.height)
                }
                .padding(24)
                .background {
                    HardwareDigits(
                        enabled: enabled,
                        onDigit: append,
                        onDelete: deleteLast,
                        onReturn: submit
                    )
                    .frame(width: 0, height: 0)
                }

            case .passphrase:
                VStack(spacing: 16) {
                    header

                    SecureField(String(localized: .lockEnterPassphrase), text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                        .plainTextEntry()
                        .submitLabel(.go)
                        .focused($isFocused)
                        .disabled(!enabled)
                        .onSubmit(submit)
                        .frame(maxWidth: 320)
                        .accessibilityIdentifier("lock-secret-field")

                    Button(String(localized: .lockUnlockAction), action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSubmit)
                }
                .padding(32)
            }
        }
        .onAppear {
            waiting = lockoutRemaining()
            isFocused = waiting == 0 && kind == .passphrase
        }
        // The countdown, once a second, for as long as there is one.
        .task(id: waiting > 0) {
            while waiting > 0 {
                message = String(localized: .lockLockedOut)
                    .replacingOccurrences(of: "%1$d", with: "\(waiting)")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waiting = lockoutRemaining()
            }
            if message != nil, !isChecking { message = nil }
            isFocused = kind == .passphrase
        }
    }

    // MARK: - Pieces

    private var header: some View {
        VStack(spacing: 0) {
            Image(systemName: "lock.fill")
                .font(.system(size: 36))
                .foregroundStyle(Color.accentColor)
            Text(.lockTitle)
                .font(.title2)
                .padding(.top, 12)
            Text(String(localized: kind == .pin ? .lockEnterPin : .lockEnterPassphrase))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            // One row whatever is in it — the error, the countdown, or the
            // wait — so the keys do not move under the thumb when it changes.
            ZStack {
                if isChecking {
                    ProgressView()
                } else {
                    Text(verbatim: message ?? " ")
                        .font(.subheadline)
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(minHeight: 24)
            .padding(.top, 16)
        }
    }

    /// As many dots as digits typed, which says how long the PIN is so far and
    /// never how long it should be; the eye shows the digits themselves,
    /// because a forgotten PIN cannot be recovered and a mistyped one is worth
    /// seeing.
    @State private var reveal = false

    private var dots: some View {
        HStack(spacing: 4) {
            ZStack {
                if reveal {
                    Text(verbatim: typed)
                        .font(.title2.monospaced())
                } else {
                    HStack(spacing: 12) {
                        ForEach(0..<typed.count, id: \.self) { _ in
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 12, height: 12)
                        }
                    }
                }
            }
            .frame(minHeight: 28)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(reveal ? typed : String(repeating: "•", count: typed.count))
            .accessibilityIdentifier("pin-dots")

            Button { reveal.toggle() } label: {
                Image(systemName: reveal ? "eye.slash" : "eye")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(String(localized: .lockRevealCd))
        }
    }

    private var keypad: some View {
        VStack(spacing: 16) {
            ForEach([["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]], id: \.self) { row in
                HStack(spacing: 16) {
                    ForEach(row, id: \.self) { digit in
                        PinKey(enabled: enabled, identifier: "pin-key-\(digit)", action: { append(digit) }) {
                            Text(verbatim: digit).font(.title)
                        }
                    }
                }
            }
            HStack(spacing: 16) {
                PinKey(enabled: enabled && !typed.isEmpty, identifier: "pin-key-delete", action: deleteLast) {
                    Image(systemName: "delete.left").font(.title2)
                }
                .accessibilityLabel(String(localized: .lockDeleteCd))
                PinKey(enabled: enabled, identifier: "pin-key-0", action: { append("0") }) {
                    Text(verbatim: "0").font(.title)
                }
                PinKey(enabled: canSubmit, prominent: true, identifier: "pin-key-unlock", action: submit) {
                    Image(systemName: "lock.open.fill").font(.title2)
                }
                .accessibilityLabel(String(localized: .lockSubmitCd))
            }
        }
    }

    // MARK: - Typing

    private func append(_ digit: String) {
        guard enabled, typed.count < AppLockSecret.pinMaximum else { return }
        typed += digit
        message = nil
    }

    private func deleteLast() {
        guard enabled, !typed.isEmpty else { return }
        typed.removeLast()
        message = nil
    }

    private var canSubmit: Bool {
        guard enabled else { return false }
        // The same floor the setter used: anything shorter cannot be right, and
        // trying it would spend one of the five attempts for nothing.
        switch kind {
        case .pin: return typed.count >= AppLockSecret.pinMinimum
        case .passphrase: return typed.count >= AppLockSecret.passphraseMinimum
        }
    }

    private func submit() {
        guard canSubmit else { return }
        let attempt = typed
        isChecking = true
        Task {
            let verdict = await onSubmit(attempt)
            isChecking = false
            typed = ""
            switch verdict {
            case .accepted:
                message = nil
            case .refused:
                message = String(localized: .lockIncorrect)
                isFocused = kind == .passphrase
            case .lockedOut(let seconds):
                waiting = seconds
            }
        }
    }
}

/// One round key of the PIN keypad: grey for a digit or delete, the accent
/// colour for unlock, as on Android. 68 points, Android's 68 dp, which keeps
/// four rows and their gaps inside a phone held sideways.
private struct PinKey<Label: View>: View {

    let enabled: Bool
    var prominent = false
    let identifier: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .frame(width: 68, height: 68)
                .background(prominent ? Color.accentColor : Color(.tertiarySystemFill), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityIdentifier(identifier)
    }
}

/// Digits, delete and return from a hardware keyboard, for the PIN keypad.
///
/// A view that becomes first responder and answers key commands, and is not a
/// text input: so it takes the keys of a keyboard plugged into an iPad, and
/// asks for no keyboard on screen. Being first responder also takes the
/// keyboard away from any field underneath the cover. Android does the same
/// with a key handler on its digit grid; SwiftUI's own key handling starts at
/// iOS 17 and the app supports 16.
private struct HardwareDigits: UIViewRepresentable {

    let enabled: Bool
    let onDigit: (String) -> Void
    let onDelete: () -> Void
    let onReturn: () -> Void

    func makeUIView(context: Context) -> KeyCatcher { KeyCatcher() }

    func updateUIView(_ view: KeyCatcher, context: Context) {
        view.enabled = enabled
        view.onDigit = onDigit
        view.onDelete = onDelete
        view.onReturn = onReturn
    }

    final class KeyCatcher: UIView {
        var enabled = true
        var onDigit: (String) -> Void = { _ in }
        var onDelete: () -> Void = {}
        var onReturn: () -> Void = {}

        override var canBecomeFirstResponder: Bool { true }

        /// Takes the keys only once the lock is really asking, and not the
        /// moment the cover appears. The cover goes up every time the app is
        /// merely inactive — the notifications pulled down — and comes down
        /// again at once when the absence was short; taking first responder
        /// then would close the keyboard of a host being edited every time.
        /// Half a second after the app is active again, a cover still in the
        /// window is a real lock.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(appBecameActive),
                name: UIApplication.didBecomeActiveNotification, object: nil
            )
            takeTheKeysSoon()
        }

        @objc private func appBecameActive() { takeTheKeysSoon() }

        private func takeTheKeysSoon() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.window != nil,
                      UIApplication.shared.applicationState == .active else { return }
                _ = self.becomeFirstResponder()
            }
        }

        override var keyCommands: [UIKeyCommand]? {
            let digits = (0...9).map { digit in
                UIKeyCommand(input: "\(digit)", modifierFlags: [], action: #selector(typedDigit(_:)))
            }
            let others = [
                UIKeyCommand(input: UIKeyCommand.inputDelete, modifierFlags: [], action: #selector(typedDelete(_:))),
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(typedReturn(_:))),
            ]
            let all = digits + others
            all.forEach { $0.wantsPriorityOverSystemBehavior = true }
            return all
        }

        @objc private func typedDigit(_ command: UIKeyCommand) {
            guard enabled, let input = command.input else { return }
            onDigit(input)
        }

        @objc private func typedDelete(_ command: UIKeyCommand) {
            guard enabled else { return }
            onDelete()
        }

        @objc private func typedReturn(_ command: UIKeyCommand) {
            guard enabled else { return }
            onReturn()
        }
    }
}
