// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Perception

/// The terminal itself: tab strip, the live view, the extra key row, and the
/// prompts the connection can raise.
///
/// Ported from the Android `TerminalScreen`. The command-history suggestion bar
/// is not here yet: it reads the shell history off the server over SFTP, so it
/// arrives with phase 6.
struct TerminalScreen: View {

    @Environment(\.appEnvironment) private var environment

    /// The appearance the app is actually showing, which the root has already
    /// resolved from the `nightMode` preference. What "follow app" follows.
    @Environment(\.colorScheme) private var colorScheme

    @Perception.Bindable var manager: SessionManager

    /// The way back to the host list, which the title bar carries once it is
    /// ours and not the system's.
    @Environment(\.dismiss) private var dismiss

    @State private var passwordInput = ""
    @State private var keyboard = KeyboardVisibility()
    @FocusState private var isPasswordFocused: Bool

    /// Whether the overlay title bar is down. True to begin with: it arrives
    /// with the screen, which teaches the gesture without a word, and then it
    /// goes.
    @State private var isBarShown = true

    /// True while a finger is on the bar, which suspends the countdown —
    /// reaching for the close button must not lose the bar half way there.
    @State private var isBarHeld = false

    /// Bumped by every tap on the terminal, to re-arm the wait even when the
    /// bar is already down.
    @State private var barTick = 0

    /// Whether the keyboard was up when the lock came down over the app, so it
    /// can be put back exactly as it was.
    @State private var keyboardWasUpBeforeLock = false

    /// The connection panel, opened from the ⋮ in the title bar.
    @State private var isShowingConnection = false

    var body: some View {
        WithPerceptionTracking {
            VStack(spacing: 0) {
                if let session = manager.selected {
                    terminal(for: session)
                } else {
                    EmptyStateView(
                        String(localized: .iosTerminalNoSessions),
                        systemImage: "terminal",
                        description: Text(.iosTerminalNoSessionsHint)
                    )
                }
            }
            // While a terminal is on screen, and only then — Android's
            // `keepScreenOn` sits on the terminal view for the same reason.
            .modifier(KeepsScreenOn(isOn: environment.preferences.keepScreenOn && manager.selected != nil))
            .navigationTitle(manager.selected?.title ?? String(localized: .terminalTitleDefault))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let session = manager.selected {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(String(localized: .actionClose), systemImage: "xmark.circle") {
                            manager.close(session)
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        moreMenu(for: session)
                    }
                }
            }
            .sheet(isPresented: $isShowingConnection) {
                if let session = manager.selected, let negotiated = session.negotiated {
                    ConnectionPanel(
                        negotiated: negotiated,
                        overMosh: session.isOverMosh,
                        onDismiss: { isShowingConnection = false }
                    )
                }
            }
            // Hidden for the whole screen, not toggled as the bar comes and
            // goes. That is the point of the design and not a shortcut: the
            // system bar lives *outside* the safe area the terminal is laid out
            // in, so showing and hiding it would resize the grid three seconds
            // after every tap, and the remote program would see a SIGWINCH each
            // time. An overlay drawn over the top rows costs the terminal
            // nothing, which is what #19 asked for. Android reached the same
            // conclusion from the other side — "an auto-hiding bar that
            // reflowed vim every three seconds would have been worse than the
            // bar".
            .toolbar(autoHidesBar ? .hidden : .visible, for: .navigationBar)
            // And the swipe back, which hiding that bar takes away. See the
            // file for the measurement that says so.
            .background(autoHidesBar ? InteractivePopGesture() : nil)
        }
    }

    // MARK: - The title bar that gets out of the way (#19)

    /// How long the bar stays down after the tap that called it, in seconds.
    /// Android's `TITLE_BAR_LINGER_MS`, and the same three seconds.
    ///
    /// Overridable in debug builds, and that is not a convenience. A UI test
    /// waits for the app to go idle before every query, a terminal with a
    /// blinking caret is never reliably idle, and the bar's whole life is three
    /// seconds plus the 0.7 it takes to leave: the same assertion passed twice
    /// and failed twice here, on unchanged code, depending on how busy the
    /// screen happened to be. Lengthening the wait is what makes "a tap brings
    /// it back" a question about the app instead of a question about the
    /// harness. The retraction itself is still measured at the real three
    /// seconds, from the other side.
    ///
    /// `#if DEBUG`, like the lock's own test hook: nothing shipped reads it.
    private static var barLinger: Double {
        #if DEBUG
        let override = UserDefaults.standard.double(forKey: "SSHBorgBarLingerSeconds")
        if override > 0 { return override }
        #endif
        return 3
    }

    /// How long it takes to leave, in seconds.
    ///
    /// Coming down it is answering a tap, so quick is right; going away it acts
    /// on its own, and something that leaves the screen abruptly reads as a
    /// glitch rather than as a retreat. Android settled on the same 700ms after
    /// looking at it on a phone, and it has the second use they found: the bar
    /// stays reachable a moment longer, and a tap during the animation reverses
    /// it.
    private static let barExit: Double = 0.7

    /// How tall the bar is, which is how much of the grid it lies over.
    ///
    /// A constant and not a measurement, unlike Android, where the bar is a
    /// `TopAppBar` whose height belongs to Material and which carries the
    /// status-bar inset the terminal also carries, so the overlap has to be
    /// measured and that shared strip subtracted. Here the bar is ours, this
    /// number is where its height comes from, and it sits inside the same safe
    /// area as the terminal — its top edge *is* the grid's first row.
    private static let barHeight: CGFloat = 44

    /// How long the far end has to be silent before it is worth saying so.
    ///
    /// Mosh's own heartbeat is every three seconds, so anything shorter would
    /// flicker on an ordinary lost packet. Android's figure, for that reason.
    private static let outOfContactAfter = 6

    /// Seconds up to a minute, then minutes: the two lines Android has, so the
    /// same silence reads the same in both apps.
    static func outOfContactLabel(_ seconds: Int) -> String {
        if seconds < 60 {
            return String(localized: .terminalNoContactSeconds)
                .replacingOccurrences(of: "%1$d", with: "\(seconds)")
        }
        return String(localized: .terminalNoContactMinutes)
            .replacingOccurrences(of: "%1$d", with: "\(seconds / 60)")
    }

    /// Whether the title bar is ours and retracts, or the system's and stays.
    private var autoHidesBar: Bool {
        environment.preferences.terminalBarAutoHide
    }

    /// The identity of the current wait. Changing any part of it starts the
    /// countdown again from the beginning.
    private struct BarWait: Equatable {
        let enabled: Bool
        let shown: Bool
        let held: Bool
        let tick: Int
        let connected: Bool
    }

    /// Calls the bar back and re-arms the wait. The tap that does this is a
    /// *confirmed* single tap — see `TerminalTouchHandling` for why that
    /// matters when the double tap is bound to Tab.
    private func showBar() {
        barTick += 1
        guard !isBarShown else { return }
        withAnimation(.easeOut(duration: 0.2)) { isBarShown = true }
    }

    /// The title bar's overflow: what is worth knowing rather than what is
    /// worth doing, one entry for now. Disabled until the handshake is over,
    /// rather than opening a panel of question marks. Android's `835f6cda`.
    private func moreMenu(for session: TerminalSession) -> some View {
        Menu {
            Button(String(localized: .connectionTitle), systemImage: "lock.shield") {
                isShowingConnection = true
            }
            .disabled(session.negotiated == nil)
        } label: {
            // Three dots standing up, as Android's overflow draws them.
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.body)
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .accessibilityLabel(Text(.terminalMoreCd))
        .accessibilityIdentifier("terminal-bar-more")
    }

    /// What the navigation bar would have drawn, drawn by us: the way back, the
    /// title, and the way to close the session.
    ///
    /// Opaque on purpose. Over a terminal a translucent bar makes both itself
    /// and the text under it unreadable — the one piece of the Android design
    /// that is about the pixels rather than the layout.
    @ViewBuilder
    private func titleBar(for session: TerminalSession) -> some View {
        let title = manager.selected?.title ?? String(localized: .terminalTitleDefault)

        HStack(spacing: 0) {
            Button {
                // The same thing the chevron did when the bar was the system's:
                // leave the terminal. `RootView` is what turns that into
                // deselecting the session.
                dismiss()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
            }
            .accessibilityLabel(Text(.actionBack))
            .accessibilityIdentifier("terminal-bar-back")

            Spacer(minLength: 0)

            Button {
                manager.close(session)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.body)
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
            }
            .accessibilityLabel(Text(.actionClose))
            .accessibilityIdentifier("terminal-bar-close")

            // Last, after the close, where Android puts its overflow.
            moreMenu(for: session)
        }
        // In an overlay rather than between the two buttons: as a third item in
        // the row it would centre between them, and they are not the same
        // width, so the title would sit off-centre by half the difference.
        .overlay {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                // Clear of the back button on one side and of the close and
                // the ⋮ on the other, the same on both so the title stays
                // centred.
                .padding(.horizontal, 96)
                .allowsHitTesting(false)
        }
        .frame(height: Self.barHeight)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .bottom) { Divider() }
        // A finger anywhere on the bar holds it there. Simultaneous, so the two
        // buttons still get their taps; the gesture only stops the clock.
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isBarHeld = true }
                .onEnded { _ in
                    isBarHeld = false
                    barTick += 1
                }
        )
        // No identifier on the bar itself. One here is handed down to
        // everything inside it and overwrites the identifiers the two buttons
        // set for themselves, so the tree came back with three elements all
        // called `terminal-title-bar` and the UI test could find neither
        // button. Seen in the tree, not deduced.
    }

    /// Height of the margin below the terminal. See its use site.
    ///
    /// 16, measured by trying: 10 was tried on the phone and the top of the keys
    /// went dead again, so the strip the terminal takes is wider than the ~11
    /// points the key geometry suggested. 16 is the value that worked, twice.
    private static let terminalTouchMargin: CGFloat = 16

    /// The colours the terminal is drawn in, and with them the colour the margin
    /// below it has to match to stay invisible.
    ///
    /// Read here rather than in `TerminalHostView` because both halves of the
    /// choice are observable and this is inside the tracking scope: the
    /// preference, and the appearance the app resolved from `nightMode`.
    ///
    /// Until 04/09/2026 there was a `Color.black` constant here instead, with a
    /// note saying it should not have to be hardcoded — `terminalColorScheme`
    /// was offered in Settings, stored, and carried in backups, and no code read
    /// it to colour anything.
    private var palette: TerminalPalette {
        .resolve(environment.preferences.terminalColorScheme, app: colorScheme)
    }

    @ViewBuilder
    private func terminal(for session: TerminalSession) -> some View {
        // Read once, into the builder block, so every use below — the terminal
        // itself and the margin under it — is the same palette and the
        // preference is read here, inside the tracking scope.
        let palette = self.palette
        let background = session.hostBackground ?? palette.background

        ZStack {
            TerminalHostView(
                session: session,
                fontSize: environment.preferences.terminalFontSize,
                palette: palette,
                hostBackground: session.hostBackground,
                doubleTapAction: environment.preferences.doubleTapAction,
                invertsScroll: environment.preferences.invertTerminalScroll,
                scrollbackLines: environment.preferences.scrollbackLines,
                onTap: autoHidesBar ? { showBar() } : nil
            )
                // No `ignoresSafeArea(.container, edges: .bottom)` here, though
                // there was from the first terminal commit until 03/09/2026.
                //
                // `safeAreaInset` below puts the bars into the container's
                // bottom safe area, and ignoring that safe area made the
                // terminal draw *underneath* them. Measured on the device: with
                // the keyboard up the window is 812, the bars 88, the keyboard
                // 291 and the terminal 433 — which is 812 exactly, leaving the
                // bars no room of their own. So the last rows were covered, and
                // the count grew with the number of bars: two under the extra
                // key row, three once the suggestion bar joined it. The cursor
                // row was among them.
                //
                // It cost touches too. SwiftTerm's own gesture recognisers were
                // live across that overlap, competing with the buttons drawn on
                // top of it.
                //
                // What it was there for — the terminal's black reaching the
                // bottom edge instead of stopping above the home indicator — is
                // now done by the bars' own background, which is where it
                // belongs.
                //
                // Deliberately *not* keyed on the session id: the view swaps the
                // terminal itself and carries the keyboard focus across. Keying
                // it here would make each switch a teardown, and the keyboard
                // would drop every time. See TerminalHostView.

            // Under the bar rather than behind it. The panel sits at the top of
            // the terminal and so does the bar, and the bar is drawn last — so
            // the question's first line was half hidden behind it, and stayed
            // there: the bar does not retract until a session is up, which is
            // exactly what a question means has not happened. Measured on the
            // simulator on 19/10/2026, with the password prompt: the headline
            // ran from y=89 under a bar covering 62 to 106.
            overlay(for: session)
                .padding(.top, autoHidesBar && isBarShown ? Self.barHeight : 0)

            // Contact lost, and still trying. The one thing a synchronised
            // screen owes whoever is looking at it: a terminal nothing is
            // arriving at looks exactly like a terminal with nothing to say, and
            // without this the difference is invisible for as long as the
            // transport is willing to wait — half an hour, by design. It appears
            // by itself and goes by itself.
            //
            // Below the bar rather than at the very top, and well above the
            // middle: Android put it a quarter down for two reasons that hold
            // here as well. At the top edge it landed on the front camera strip
            // of the first tablet it was tried on, and at the centre the
            // keyboard covers it, because the terminal does not always get its
            // space back when the keyboard comes up.
            if session.outOfContactSeconds >= Self.outOfContactAfter {
                Text(Self.outOfContactLabel(session.outOfContactSeconds))
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(.systemRed).opacity(0.9), in: .capsule)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 96)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // Drawn over the terminal's first rows rather than above them, so
            // the grid underneath never changes size. Last in the stack, so it
            // is over the status overlays too — they are the ones that cover
            // the whole terminal, and the way out of a failed connection has to
            // stay reachable.
            if autoHidesBar {
                VStack(spacing: 0) {
                    if isBarShown {
                        titleBar(for: session)
                            .transition(.move(edge: .top))
                    }
                    Spacer(minLength: 0)
                }
                // So the bar leaves at the top edge of the terminal instead of
                // sliding up over whatever the system draws above it.
                .clipped()
            }
        }
        // The lock covers the app; it does not take the keyboard with it.
        //
        // The cover is a view drawn over everything else, and drawing over a
        // view does not touch the responder chain: the terminal underneath
        // stays first responder, so the keyboard comes straight back up over
        // the gate. Measured on the simulator on 19/10/2026 with the timeout
        // set to zero — the gate up, its Unlock button on screen, and the
        // keyboard over it. Android has the same shape and fixed it in
        // `a967af2` ("it appeared over the lock screen").
        //
        // Put back on the way out, and only if it was there: the session is
        // the same one, and arriving at a prompt that had a keyboard to find
        // it gone would be its own small annoyance. That is Android's rule too
        // — every session remembers whether the keyboard was up.
        .onValueChange(of: environment.lock.isLocked) { locked in
            if locked {
                keyboardWasUpBeforeLock = session.terminalView.isFirstResponder
                _ = session.terminalView.resignFirstResponder()
            } else if keyboardWasUpBeforeLock {
                keyboardWasUpBeforeLock = false
                _ = session.terminalView.becomeFirstResponder()
            }
        }
        // The countdown, which does not start until the session is up.
        //
        // It used to run from the moment the screen appeared, and with password
        // auth that meant the three seconds were spent while the user was still
        // typing a password — or reading a host key fingerprint — so they
        // arrived at the shell to find the bar already gone. Never having seen
        // it, they could not have learnt that a tap brings it back: a bar whose
        // whole design is to teach its own gesture, shown only to people who
        // connect with a key and are quick about it. Android shipped the same
        // mistake in 1.19.0 and was told about it from a tablet; here the
        // integration host connects with a key, which is exactly why nobody saw
        // it either.
        //
        // Restarted from scratch whenever any part of the identity moves, which
        // is what `task(id:)` is for: a tap arriving while the bar is already
        // down must push the moment it goes away, and a finger on the bar must
        // stop the clock rather than pause it.
        //
        // A connection that fails or drops leaves the bar where it is, which is
        // right: the panel over the terminal then holds the way out, and the
        // bar beside it holds the way back.
        .task(id: BarWait(
            enabled: autoHidesBar,
            shown: isBarShown,
            held: isBarHeld,
            tick: barTick,
            connected: session.phase == .connected
        )) {
            guard autoHidesBar, isBarShown, !isBarHeld, session.phase == .connected else { return }
            try? await Task.sleep(nanoseconds: UInt64(Self.barLinger * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: Self.barExit)) { isBarShown = false }
        }
        // Every bar lives in the bottom inset, tabs closest to the terminal —
        // the Android order, and the reason is the thumb: the tab strip is the
        // control reached for most often while typing, and at the top of a phone
        // it is the hardest place to reach. The numbered picker opens upward,
        // away from the strip, so it never covers the tab that spawned it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The pin's binding used to be built by hand, and its getter read
            // the preference from inside an escaping closure — outside the
            // tracking scope, which the device reported four times.
            // @Perception.Bindable is what the warning itself recommends: a
            // projected binding that carries the tracking with it. It is
            // declared here, where it is used, because a local property wrapper
            // is visible only in its own scope.
            @Perception.Bindable var preferences = environment.preferences

            VStack(spacing: 0) {
                // A margin between the terminal and everything below it, in the
                // terminal's own colour so it reads as part of the terminal
                // rather than as a seam.
                //
                // Whatever sits directly under the terminal loses its top few
                // points — the key bar when it is closest, the suggestion bar
                // when that is. It follows the boundary and not the control,
                // which is what ruled the buttons out: "I can only click the
                // suggestions in their lower part". The frames do not overlap
                // (terminal ends at 485, bar starts at 485, measured on the
                // device), so this is gesture arbitration, and no `contentShape`
                // on a button reaches it.
                //
                // It has to be *here*, outside the terminal's representable.
                // Two earlier attempts put it inside — first refusing touches
                // along the container's bottom edge, then insetting the terminal
                // within its own container — and neither changed anything: the
                // boundary that matters is the one SwiftUI lays out, not the one
                // inside. "The bar must be outside the terminal", as he put it.
                //
                // `allowsHitTesting(false)`: nothing here is meant to be
                // pressable. It is a sacrificial margin, and it costs a row.
                // The host's background when it chose one (OSC 11), so the
                // margin does not draw a band of the theme's under it.
                Color(uiColor: background)
                    .frame(height: Self.terminalTouchMargin)
                    .allowsHitTesting(false)


                // Not gated on the phase: switching away from a session that
                // failed is exactly when the tabs are needed most.
                if manager.sessions.count > 1 {
                    Divider()
                    SessionTabRow(manager: manager)
                }

                if session.phase == .connected {
                    ForwardingNotice(statuses: session.forwardingStatus)
                    ClipboardNotice(session: session)
                    // Paused in word mode: that is the mode which turns
                    // autocorrection on, so iOS puts its own QuickType strip
                    // directly above ours and the two compete for the same
                    // glance and the same tap.
                    //
                    // The list is emptied rather than the bar hidden. With the
                    // bar sticky, hiding it would resize the terminal on every
                    // word-mode toggle, which is the one thing that option
                    // exists to prevent — and empty-plus-sticky is already the
                    // reserved-height case, so nothing moves. Leaving word mode
                    // brings the chips straight back.
                    SuggestionBar(
                        suggestions: session.wordMode ? [] : session.suggestions,
                        isSticky: environment.preferences.suggestionsBarSticky
                    ) { command in
                        session.apply(suggestion: command)
                    }
                    // With the keyboard, or without it when pinned. Showing it
                    // unconditionally — which is what happened before — left the
                    // pin controlling nothing at all.
                    //
                    // Read into a constant first, because `||` short-circuits.
                    // Written inline after `keyboard.isVisible`, the preference
                    // was never read while the keyboard was up — which is
                    // exactly when the pin is pressed — so no dependency on it
                    // was ever registered, nothing re-rendered, and the pin's
                    // own icon never changed. The value did change underneath;
                    // nobody was watching. Reported from the device on
                    // 03/09/2026 as "it is as if the button were not a button".
                    let isPinned = environment.preferences.extraKeysBarPinned
                    // And while a tap is a click, keyboard or not: the way
                    // back lives on this bar, and a bar that went away with
                    // the keyboard would take it along. Android's `8efbaa3`.
                    let divertsTap = session.divertsTap
                    if keyboard.isVisible || isPinned || divertsTap {
                        // Both read here, inside the tracking scope, so
                        // choosing another bar — from Settings or from the
                        // switch key on the bar itself — redraws this.
                        let bar = environment.preferences.extraBar
                        let bars = environment.preferences.allExtraBars
                        ExtraKeyBar(
                            bar: bar,
                            state: ExtraBarState(
                                ctrlActive: session.ctrlActive,
                                altActive: session.altActive,
                                wordMode: session.wordMode,
                                pinned: isPinned,
                                keyboardVisible: keyboard.isVisible,
                                tapAsClick: session.tapAsClick,
                                mouseWanted: session.mouseWanted,
                                onCtrlToggle: { session.ctrlActive.toggle() },
                                onAltToggle: { session.altActive.toggle() },
                                onWordModeToggle: { session.wordMode.toggle() },
                                onPinToggle: { preferences.extraKeysBarPinned.toggle() },
                                onKeyboardToggle: {
                                    // The title bar comes back with it, as on
                                    // Android. While a tap is a click it has no
                                    // other way back, and the two are the same
                                    // wish: the furniture again, for a moment.
                                    if autoHidesBar { showBar() }
                                    if keyboard.isVisible {
                                        _ = session.terminalView.resignFirstResponder()
                                    } else {
                                        _ = session.terminalView.becomeFirstResponder()
                                    }
                                },
                                onTapClickToggle: { session.tapAsClick.toggle() },
                                // Ends the session without asking, like the
                                // title bar's own close, which is why no preset
                                // carries it.
                                onDisconnect: { manager.close(session) },
                                onKey: { session.sendExtraKey($0) },
                                cursorKeys: { session.cursorKey($0) }
                            ),
                            bars: bars,
                            onSelectBar: { environment.preferences.extraBarSelectedID = $0 }
                        )
                    }
                }
            }
        }
        .task(id: session.id) {
            // Only drive the first connection; a reconnect is user-initiated.
            if session.phase == .connecting {
                session.titleBarOverlap = autoHidesBar ? Self.barHeight : 0
                // Out of the way from the start when the screen is going to be
                // the server's. Under mosh the first screenful cannot be kept
                // clear by line feeds of our own — the screen is the far end's
                // and the client may not write into it — so the bar retracts
                // instead of covering it. The host's switch answers this,
                // because the bar's countdown is shorter than a login.
                if session.barWouldHideOutput { isBarShown = false }
                await session.connect()
            }
        }
        // The same value again, because the session reconnects by itself — the
        // app coming back to a link that dropped while it was away does not
        // come through the task above — and the preference can have moved in
        // between. In both places rather than only in this one: the order two
        // `task` modifiers run in is SwiftUI's business, and the first login is
        // the one moment the value has to already be right.
        .task(id: autoHidesBar) {
            session.titleBarOverlap = autoHidesBar ? Self.barHeight : 0
        }
        .task(id: session.barWouldHideOutput) {
            // The transport's own answer, which arrives a login later than the
            // host's switch and is the one to believe. A session that fell back
            // to SSH gets its bar back; one that got mosh keeps it away.
            guard autoHidesBar else { return }
            if session.barWouldHideOutput {
                withAnimation(.easeInOut(duration: Self.barExit)) { isBarShown = false }
            } else if session.phase == .connected {
                // Only for a session that *became* an SSH one, which is the
                // stale answer this exists to correct. Not on the way in, where
                // the bar is already where it belongs and showing it again would
                // restart a countdown the user may have ended with a tap.
                withAnimation(.easeOut(duration: 0.2)) { isBarShown = true }
            }
        }
        .task(id: session.phase == .connected) {
            // History comes over its own SFTP connection, so it can only be
            // fetched once the credentials are known to work.
            guard session.phase == .connected else { return }
            await session.loadHistory(preferences: environment.preferences)
        }
    }

    @ViewBuilder
    private func overlay(for session: TerminalSession) -> some View {
        switch session.phase {
        case .connecting:
            StatusOverlay(
                kind: .working,
                message: String(localized: .iosTerminalConnecting)
                    .replacingOccurrences(of: "%1$@", with: session.host.hostname),
                actions: AnyView(EmptyView())
            )

        case .failed(let message):
            // The headline stays short and the server's own words go in the
            // detail: "Connection failed" is what the user needs first, and
            // "Unable to exchange encryption keys" is what they need to paste
            // into a search or a message to whoever runs the server.
            StatusOverlay(
                kind: .failure,
                message: String(localized: .terminalConnectionFailed),
                detail: message,
                actions: AnyView(
                    HStack {
                        Button(String(localized: .iosActionRetry)) { Task { await session.connect() } }
                            .buttonStyle(.borderedProminent)
                        Button(String(localized: .actionClose)) { manager.close(session) }
                    }
                )
            )

        case .disconnected(let reason):
            StatusOverlay(
                kind: .ended,
                message: String(localized: .terminalDisconnected),
                detail: reason,
                actions: AnyView(
                    HStack {
                        Button(String(localized: .iosActionReconnect)) { Task { await session.connect() } }
                            .buttonStyle(.borderedProminent)
                        Button(String(localized: .actionClose)) { manager.close(session) }
                    }
                )
            )

        case .needsHostKeyApproval(let info, let isChange):
            // In the layout, not a system alert.
            //
            // As an alert it sat over an empty black terminal, and someone who
            // did not notice it — or brushed it away — was left staring at that
            // black screen with nothing saying what it waited for. It cost an
            // hour of misdiagnosis during testing, which is a fair warning about
            // what it costs a user.
            //
            // ⚠️ An earlier version of this comment claimed Android does the
            // same for the same reason. It does not: `HostKeyDialog` there is a
            // plain `AlertDialog`, as is its password prompt, in the terminal as
            // well as in the file browser. This is a deliberate divergence, and
            // the measurements behind it are in `ConnectionPrompt`.
            ConnectionPrompt.hostKey(
                info,
                // The machine that presented the key, which in a chain may be a
                // hop and not the host the tab is for: each unknown one is asked
                // about on its own now, and the name has to say which.
                hostname: KnownHostsLine.hostAndPort(fromMarker: info.marker)?.host ?? session.host.hostname,
                isChange: isChange,
                onTrust: { Task { await session.connect(acceptHostKey: true) } },
                onReject: { manager.close(session) }
            )

        case .needsPassword(let banner):
            // Same panel as the host key prompt above, for the reasons and the
            // pixel measurements recorded in `ConnectionPrompt`.
            ConnectionPrompt.password(
                for: session.host.username,
                at: session.host.hostname,
                banner: banner,
                text: $passwordInput,
                isFocused: $isPasswordFocused,
                onConnect: { submitPassword(for: session) },
                onCancel: { manager.close(session) }
            )

        case .moshUnavailable(let failure):
            // The same in-layout panel as the other two questions, for the
            // reasons recorded in `ConnectionPrompt`, and with the two answers
            // Android settled on. Carrying on costs nothing: the SSH session is
            // already open and is the one that started the server.
            ConnectionPrompt.moshUnavailable(
                failure,
                onCarryOn: { Task { await session.continueOverSSH() } },
                onLeave: {
                    session.leaveAfterMoshFailed()
                    manager.close(session)
                }
            )

        case .connected:
            EmptyView()
        }
    }


    // MARK: - Prompts

    /// Hands the password to the session and forgets it here.
    private func submitPassword(for session: TerminalSession) {
        let password = passwordInput
        passwordInput = ""
        isPasswordFocused = false
        Task { await session.connect(password: password) }
    }

}

/// Holds the idle timer off while the screen is showing and the setting is on.
///
/// The timer is app-wide, so leaving the screen has to put it back: a terminal
/// closed with the setting on would otherwise keep the phone awake on the host
/// list, or anywhere else, until the app quits.
private struct KeepsScreenOn: ViewModifier {

    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { UIApplication.shared.isIdleTimerDisabled = isOn }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .onValueChange(of: isOn) { on in UIApplication.shared.isIdleTimerDisabled = on }
    }
}

private struct SessionTabRow: View {

    @Perception.Bindable var manager: SessionManager

    /// The host whose sessions are being picked, when its group is expanded.
    @State private var expandedHostID: Int64?

    /// Sessions grouped by host, in the order the hosts were first opened, so
    /// the strip does not reshuffle itself as sessions come and go.
    private var byHost: [(hostID: Int64, label: String, sessions: [TerminalSession])] {
        var order: [Int64] = []
        var groups: [Int64: [TerminalSession]] = [:]

        for session in manager.sessions {
            let id = session.host.id ?? -1
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(session)
        }

        return order.map { id in
            let sessions = groups[id] ?? []
            return (id, sessions.first?.host.label ?? "", sessions)
        }
    }

    private var isMultiHost: Bool { byHost.count > 1 }

    var body: some View {
        WithPerceptionTracking {
            VStack(spacing: 0) {
                if let expanded = expandedGroup {
                    sessionPicker(for: expanded)
                    Divider()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if isMultiHost {
                            ForEach(byHost, id: \.hostID) { group in
                                hostTab(group)
                            }
                        } else {
                            ForEach(manager.sessions) { session in
                                // Escaping row builder, outside the wrapper on
                                // the body above. Without this the tab keeps the
                                // title the session had when the strip was built,
                                // and the shell changes it on every `cd`.
                                WithPerceptionTracking {
                                    sessionTab(session, title: session.title)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }
            // Opaque: the terminal ignores the bottom safe area and draws underneath
            // this strip, so anything translucent here reads as terminal output.
            .background(Color(.systemBackground))
            // Collapse the picker as soon as its host is no longer the point.
            .onValueChange(of: manager.selectedID) { _ in
                if let expandedHostID, manager.selected?.host.id != expandedHostID {
                    self.expandedHostID = nil
                }
            }
        }
    }

    private var expandedGroup: (hostID: Int64, label: String, sessions: [TerminalSession])? {
        guard let expandedHostID else { return nil }
        return byHost.first { $0.hostID == expandedHostID }
    }

    /// One tab per host. A single session jumps straight there; several toggle
    /// the picker instead, because guessing which one the user meant would be
    /// wrong half the time.
    private func hostTab(_ group: (hostID: Int64, label: String, sessions: [TerminalSession])) -> some View {
        let containsSelection = group.sessions.contains { $0.id == manager.selected?.id }

        return Button {
            if group.sessions.count == 1 {
                manager.selectedID = group.sessions.first?.id
                expandedHostID = nil
            } else {
                expandedHostID = (expandedHostID == group.hostID) ? nil : group.hostID
            }
        } label: {
            HStack(spacing: 6) {
                statusDot(for: group.sessions)
                Text(group.label)
                    .lineLimit(1)
                    .font(.footnote)

                if group.sessions.count > 1 {
                    Text(verbatim: "\(group.sessions.count)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.25), in: .capsule)
                    // Points where the picker will go: up to open, down to put
                    // it away. The strip sits at the bottom of the screen, so
                    // the arrow that means "more" is the one pointing up.
                    Image(systemName: expandedHostID == group.hostID ? "chevron.down" : "chevron.up")
                        .font(.caption2)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                containsSelection ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground),
                in: .rect(cornerRadius: 8)
            )
        }
        .buttonStyle(.plain)
    }

    private func sessionTab(_ session: TerminalSession, title: String) -> some View {
        let isSelected = session.id == manager.selected?.id

        return Button {
            manager.selectedID = session.id
            expandedHostID = nil
        } label: {
            HStack(spacing: 6) {
                statusDot(for: [session])
                Text(title)
                    .lineLimit(1)
                    .font(.footnote)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isSelected ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground),
                in: .rect(cornerRadius: 8)
            )
        }
        .buttonStyle(.plain)
    }

    /// The numbered sessions of one host, in the layout rather than over it.
    private func sessionPicker(
        for group: (hostID: Int64, label: String, sessions: [TerminalSession])
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(group.sessions.enumerated()), id: \.element.id) { index, session in
                    sessionTab(
                        session,
                        title: String(localized: .sessionPickerSessionLabel)
                            .replacingOccurrences(of: "%1$d", with: "\(index + 1)")
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.tertiarySystemBackground))
    }

    /// One dot for a whole host: the worst state among its sessions, so a
    /// collapsed group cannot hide a connection that has dropped.
    private func statusDot(for sessions: [TerminalSession]) -> some View {
        let color: Color = if sessions.contains(where: { isBad($0.phase) }) {
            .red
        } else if sessions.contains(where: { needsAnswer($0.phase) }) {
            .orange
        } else if sessions.contains(where: { $0.phase == .connecting }) {
            .yellow
        } else {
            .green
        }

        return Circle().fill(color).frame(width: 7, height: 7)
    }

    private func isBad(_ phase: TerminalSession.Phase) -> Bool {
        switch phase {
        case .failed, .disconnected: true
        default: false
        }
    }

    private func needsAnswer(_ phase: TerminalSession.Phase) -> Bool {
        switch phase {
        case .needsPassword, .needsHostKeyApproval, .moshUnavailable: true
        default: false
        }
    }
}
