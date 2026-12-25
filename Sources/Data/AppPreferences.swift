// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Perception

/// User settings, backed by `UserDefaults`.
///
/// This is the iOS counterpart of the Android `AppPreferences` (DataStore).
/// Storage keys, default values and the exported JSON shape are kept identical
/// so a settings backup restores correctly across platforms — see
/// ``exportSettings()``.
///
/// Properties are computed rather than stored so that `UserDefaults` stays the
/// single source of truth; `access` and `withMutation` are what make them
/// observable by SwiftUI.
@Perceptible
final class AppPreferences {

    @PerceptionIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: Self.registeredDefaults)
    }

    // MARK: - Keys

    private enum Key: String, CaseIterable {
        case biometricLock = "biometric_lock"
        case lockMode = "lock_mode"
        case extraKeysBarPinned = "extra_keys_bar_pinned"
        case keychainEncryption = "keystore_encryption"
        case confirmExit = "confirm_exit"
        case lockTimeoutSeconds = "lock_timeout_seconds"
        case jailbreakWarningAcknowledged = "root_warning_acknowledged"
        case invertTerminalScroll = "invert_terminal_scroll"
        case nightMode = "night_mode"
        case allowScreenshots = "allow_screenshots"
        case scrollbackLines = "scrollback_lines"
        case moshSessionMinutes = "mosh_session_minutes"
        case terminalFontSize = "terminal_font_size"
        case keepScreenOn = "keep_screen_on"
        case terminalBarAutoHide = "terminal_bar_auto_hide"
        case terminalHideStatusBar = "terminal_hide_status_bar"
        case terminalColorScheme = "terminal_color_scheme"
        case doubleTapAction = "double_tap_action"
        case hostSortMode = "host_sort_mode"
        case historySuggestions = "history_suggestions"
        case tapIsClick = "tap_is_click"
        case suggestionsBarSticky = "suggestions_bar_sticky"
        case sftpSortDirsFirst = "sftp_sort_dirs_first"
        case securityReminderDismissed = "security_reminder_dismissed"
        case privacyPolicyAccepted = "privacy_policy_accepted"
        case extraBarSelected = "extra_bar_selected"
        case extraBarCustom = "extra_bar_custom"
    }

    /// Registered so that an untouched key reads back its Android default rather
    /// than `UserDefaults`' zero/false.
    private static let registeredDefaults: [String: Any] = [
        Key.lockTimeoutSeconds.rawValue: 60,
        Key.nightMode.rawValue: NightMode.followSystem.rawValue,
        Key.scrollbackLines.rawValue: Limits.defaultScrollbackLines,
        Key.moshSessionMinutes.rawValue: MoshPatience.defaultMinutes,
        Key.terminalFontSize.rawValue: Limits.defaultTerminalFontSize,
        Key.terminalColorScheme.rawValue: TerminalColorScheme.dark.rawValue,
        Key.doubleTapAction.rawValue: DoubleTapAction.none.rawValue,
        Key.hostSortMode.rawValue: HostSort.alphabetical.rawValue,
        Key.historySuggestions.rawValue: true,
        Key.terminalBarAutoHide.rawValue: true,
        Key.sftpSortDirsFirst.rawValue: true,
        Key.extraBarSelected.rawValue: ExtraBarPresets.standardID,
    ]

    // MARK: - Security

    /// How the app asks to be unlocked.
    ///
    /// Replaces the old `biometric_lock` boolean and reads it when the new key
    /// has never been written, so a user who had biometrics on keeps it after an
    /// update rather than silently losing the lock. That fallback is the whole
    /// reason the old key is still here.
    ///
    /// Deliberately **not** in the settings backup, along with keychain
    /// encryption: both are gates tied to what this device can do, and restoring
    /// one blindly could lock the user out of the app or claim a protection that
    /// is not actually in place.
    var lockMode: LockMode {
        get {
            access(keyPath: \.lockMode)
            if defaults.object(forKey: Key.lockMode.rawValue) == nil {
                return defaults.bool(forKey: Key.biometricLock.rawValue) ? .biometric : .none
            }
            return LockMode(rawValue: defaults.integer(forKey: Key.lockMode.rawValue)) ?? .none
        }
        set { write(newValue.rawValue, Key.lockMode, keyPath: \.lockMode) }
    }

    /// Keeps the extra key row on screen when the keyboard is closed.
    var extraKeysBarPinned: Bool {
        get { read(Key.extraKeysBarPinned, keyPath: \.extraKeysBarPinned) }
        set { write(newValue, Key.extraKeysBarPinned, keyPath: \.extraKeysBarPinned) }
    }

    // MARK: - Extra-key bar

    /// Id of the extra-key bar layout in use: a preset or a custom bar. Stored
    /// as the id rather than the bar so a preset can change between versions
    /// and the choice still points at it.
    var extraBarSelectedID: String {
        get { read(Key.extraBarSelected, keyPath: \.extraBarSelectedID) ?? ExtraBarPresets.standardID }
        set { write(newValue, Key.extraBarSelected, keyPath: \.extraBarSelectedID) }
    }

    /// The user's own bars, stored as one JSON array in the Android shape.
    var customExtraBars: [ExtraBar] {
        get { ExtraBarJSON.decodeAll(read(Key.extraBarCustom, keyPath: \.customExtraBars)) }
        set { write(ExtraBarJSON.encodeAllToString(newValue), Key.extraBarCustom, keyPath: \.customExtraBars) }
    }

    /// Custom bars first, then the presets — the order every picker shows.
    var allExtraBars: [ExtraBar] {
        customExtraBars + ExtraBarPresets.all
    }

    /// The bar to render: the selected one, or the standard preset when the
    /// id no longer resolves — a custom bar deleted on another device and
    /// restored from its backup, say.
    var extraBar: ExtraBar {
        let id = extraBarSelectedID
        return customExtraBars.first { $0.id == id } ?? ExtraBarPresets.byID(id) ?? ExtraBarPresets.standard
    }

    /// Whether private keys and passwords are stored encrypted. Named
    /// `keystore_encryption` on disk, matching Android.
    var keychainEncryption: Bool {
        get { read(Key.keychainEncryption, keyPath: \.keychainEncryption) }
        set { write(newValue, Key.keychainEncryption, keyPath: \.keychainEncryption) }
    }

    /// Seconds of backgrounding before the app locks. `0` locks immediately.
    var lockTimeoutSeconds: Int {
        get { read(Key.lockTimeoutSeconds, keyPath: \.lockTimeoutSeconds) }
        set { write(max(0, newValue), Key.lockTimeoutSeconds, keyPath: \.lockTimeoutSeconds) }
    }

    var jailbreakWarningAcknowledged: Bool {
        get { read(Key.jailbreakWarningAcknowledged, keyPath: \.jailbreakWarningAcknowledged) }
        set { write(newValue, Key.jailbreakWarningAcknowledged, keyPath: \.jailbreakWarningAcknowledged) }
    }

    var securityReminderDismissed: Bool {
        get { read(Key.securityReminderDismissed, keyPath: \.securityReminderDismissed) }
        set { write(newValue, Key.securityReminderDismissed, keyPath: \.securityReminderDismissed) }
    }

    var privacyPolicyAccepted: Bool {
        get { read(Key.privacyPolicyAccepted, keyPath: \.privacyPolicyAccepted) }
        set { write(newValue, Key.privacyPolicyAccepted, keyPath: \.privacyPolicyAccepted) }
    }

    // MARK: - Appearance and behaviour

    /// Kept only so that a settings backup round-trips without losing the value.
    ///
    /// Android asks before Back closes the app; an iOS app is never closed from
    /// inside itself, so nothing here reads this and Settings does not offer it.
    var confirmExit: Bool {
        get { read(Key.confirmExit, keyPath: \.confirmExit) }
        set { write(newValue, Key.confirmExit, keyPath: \.confirmExit) }
    }

    /// Lists folders before files in the file browser. On by default, which is
    /// the order the server listing already arrives in.
    var sftpSortDirsFirst: Bool {
        get { read(Key.sftpSortDirsFirst, keyPath: \.sftpSortDirsFirst) }
        set { write(newValue, Key.sftpSortDirsFirst, keyPath: \.sftpSortDirsFirst) }
    }

    var invertTerminalScroll: Bool {
        get { read(Key.invertTerminalScroll, keyPath: \.invertTerminalScroll) }
        set { write(newValue, Key.invertTerminalScroll, keyPath: \.invertTerminalScroll) }
    }

    var nightMode: NightMode {
        get { NightMode(rawValue: read(Key.nightMode, keyPath: \.nightMode)) ?? .followSystem }
        set { write(newValue.rawValue, Key.nightMode, keyPath: \.nightMode) }
    }

    /// Kept only so that a settings backup round-trips without losing the value.
    ///
    /// iOS has no equivalent of Android's `FLAG_SECURE`: an app cannot prevent
    /// screenshots. There is deliberately no setting for this in the iOS UI —
    /// exposing a toggle that does nothing would be worse than omitting it.
    var allowScreenshots: Bool {
        get { read(Key.allowScreenshots, keyPath: \.allowScreenshots) }
        set { write(newValue, Key.allowScreenshots, keyPath: \.allowScreenshots) }
    }

    /// Clamped where it is stored, because it is spent as soon as a terminal
    /// opens and a backup can be edited by hand. Android found the cost of not
    /// doing so (`2fbe933`): two billion lines from a file was an out-of-memory
    /// crash on the way to the first prompt. The range is Android's.
    var scrollbackLines: Int {
        get { read(Key.scrollbackLines, keyPath: \.scrollbackLines) }
        set {
            let clamped = min(max(newValue, Limits.minScrollbackLines), Limits.maxScrollbackLines)
            write(clamped, Key.scrollbackLines, keyPath: \.scrollbackLines)
        }
    }

    /// How long a mosh session outlives its network, in minutes: the figure the
    /// server is told, from which the client's own patience is derived. See
    /// ``MoshPatience``, which also clamps it.
    var moshSessionMinutes: Int {
        get { MoshPatience.serverMinutes(read(Key.moshSessionMinutes, keyPath: \.moshSessionMinutes)) }
        set { write(MoshPatience.serverMinutes(newValue), Key.moshSessionMinutes, keyPath: \.moshSessionMinutes) }
    }

    var terminalFontSize: Int {
        get { read(Key.terminalFontSize, keyPath: \.terminalFontSize) }
        set {
            let clamped = min(max(newValue, Limits.minTerminalFontSize), Limits.maxTerminalFontSize)
            write(clamped, Key.terminalFontSize, keyPath: \.terminalFontSize)
        }
    }

    var keepScreenOn: Bool {
        get { read(Key.keepScreenOn, keyPath: \.keepScreenOn) }
        set { write(newValue, Key.keepScreenOn, keyPath: \.keepScreenOn) }
    }

    /// Whether the terminal's title bar retracts by itself (#19).
    ///
    /// Default on, as on Android: a fixed bar costs the terminal about three
    /// lines for good, and as an overlay it costs none — it draws over the top
    /// rows instead of pushing them down, so the grid never changes size and the
    /// remote program never sees a resize.
    ///
    /// In the settings backup since 1.4.0. It was left out while Android's own
    /// backup left it out, because the two files have to describe the same set
    /// of keys; Android found the omission was an accident and added it
    /// (`687bfb9`), so this followed.
    var terminalBarAutoHide: Bool {
        get { read(Key.terminalBarAutoHide, keyPath: \.terminalBarAutoHide) }
        set { write(newValue, Key.terminalBarAutoHide, keyPath: \.terminalBarAutoHide) }
    }

    /// Android's "hide the status bar in the terminal". iOS has no such setting
    /// here, so like ``allowScreenshots`` this is kept only so that a settings
    /// backup made on Android comes back to it with the value it left with.
    var terminalHideStatusBar: Bool {
        get { read(Key.terminalHideStatusBar, keyPath: \.terminalHideStatusBar) }
        set { write(newValue, Key.terminalHideStatusBar, keyPath: \.terminalHideStatusBar) }
    }

    var terminalColorScheme: TerminalColorScheme {
        get { TerminalColorScheme(rawValue: read(Key.terminalColorScheme, keyPath: \.terminalColorScheme)) ?? .dark }
        set { write(newValue.rawValue, Key.terminalColorScheme, keyPath: \.terminalColorScheme) }
    }

    var doubleTapAction: DoubleTapAction {
        get { DoubleTapAction(rawValue: read(Key.doubleTapAction, keyPath: \.doubleTapAction)) ?? .none }
        set { write(newValue.rawValue, Key.doubleTapAction, keyPath: \.doubleTapAction) }
    }

    /// Order of the host list and its groups (#16). See ``HostSort``.
    var hostSortMode: HostSort {
        get { HostSort.mode(for: read(Key.hostSortMode, keyPath: \.hostSortMode)) }
        set { write(newValue.rawValue, Key.hostSortMode, keyPath: \.hostSortMode) }
    }

    var historySuggestions: Bool {
        get { read(Key.historySuggestions, keyPath: \.historySuggestions) }
        set { write(newValue, Key.historySuggestions, keyPath: \.historySuggestions) }
    }

    /// Whether a session starts with a tap handed to the application as a
    /// click, while one asks for the mouse. Off by default, as on Android
    /// (`8efbaa3`): it changes what the commonest gesture on the screen does,
    /// so the people who want it should find it before anybody else meets it
    /// by surprise. The key bar switches it per session from there.
    var tapIsClick: Bool {
        get { read(Key.tapIsClick, keyPath: \.tapIsClick) }
        set { write(newValue, Key.tapIsClick, keyPath: \.tapIsClick) }
    }

    var suggestionsBarSticky: Bool {
        get { read(Key.suggestionsBarSticky, keyPath: \.suggestionsBarSticky) }
        set { write(newValue, Key.suggestionsBarSticky, keyPath: \.suggestionsBarSticky) }
    }

    // MARK: - Observable plumbing

    // `bool(forKey:)` and `integer(forKey:)` honour the registered defaults, so
    // an untouched key already reads back the Android default. The key path is
    // only there to drive observation; it is generic over the property type
    // because several properties are enums rather than raw integers.

    private func read<V>(_ key: Key, keyPath: KeyPath<AppPreferences, V>) -> Bool {
        access(keyPath: keyPath)
        return defaults.bool(forKey: key.rawValue)
    }

    private func read<V>(_ key: Key, keyPath: KeyPath<AppPreferences, V>) -> Int {
        access(keyPath: keyPath)
        return defaults.integer(forKey: key.rawValue)
    }

    private func read<V>(_ key: Key, keyPath: KeyPath<AppPreferences, V>) -> String? {
        access(keyPath: keyPath)
        return defaults.string(forKey: key.rawValue)
    }

    private func write<T, V>(_ value: T, _ key: Key, keyPath: KeyPath<AppPreferences, V>) {
        withMutation(keyPath: keyPath) {
            defaults.set(value, forKey: key.rawValue)
        }
    }
}

// MARK: - Enumerations

extension AppPreferences {

    /// Raw values match Android's `AppCompatDelegate` constants, because they are
    /// written verbatim into the shared JSON backup.
    /// Matching the Android constants exactly, because the value is stored and
    /// compared across platforms in every other preference.
    enum LockMode: Int, CaseIterable {
        case none = 0
        /// Biometrics, falling back to the device passcode when none is enrolled.
        case biometric = 1
        /// Passcode or biometrics, whichever the user prefers.
        case device = 2
        /// The app's own PIN or passphrase, which needs no device hardware and
        /// is not the device's passcode. Android's `LOCK_SECRET`, value and all.
        /// See ``AppLockSecret``.
        case secret = 3
    }

    /// Raw values are Android's `AppCompatDelegate.MODE_NIGHT_*`, deliberately,
    /// so a backup carries between the two apps unchanged.
    enum NightMode: Int, CaseIterable {
        case followSystem = -1
        case light = 1
        case dark = 2
    }

    enum TerminalColorScheme: Int, CaseIterable {
        case dark = 0
        case light = 1
        case followApp = 2
    }

    enum DoubleTapAction: Int, CaseIterable {
        case none = 0
        case tab = 1
        case tabTwice = 2
    }

    enum Limits {
        static let defaultTerminalFontSize = 13
        static let minTerminalFontSize = 8
        static let maxTerminalFontSize = 32
        static let defaultScrollbackLines = 2000
        static let minScrollbackLines = 100
        static let maxScrollbackLines = 50_000
    }
}

// MARK: - Settings backup

extension AppPreferences {

    /// Every key this class stores. The backup test checks each one is either
    /// exported or in ``keysLeftOutOfTheBackup``.
    static var storedKeys: Set<String> { Set(Key.allCases.map(\.rawValue)) }

    /// The stored keys that never travel, and why, in Android's three kinds
    /// (`687bfb9`, where three settings turned out to have been missing from
    /// the backup for several releases with nothing to say so):
    ///
    /// - **the app lock**: a restored lock, on a device whose owner cannot
    ///   answer it, locks them out of their own hosts. The PIN's own hash and
    ///   lockout live in ``AppLockSecret`` and are not preferences at all.
    ///   ``lockTimeoutSeconds`` does travel: on its own it unlocks nothing;
    /// - **what is bound to this device**: the keychain encryption flag names
    ///   a key that cannot leave the phone it was made on;
    /// - **answers given once**: a warning dismissed on one phone was not read
    ///   on the next, and a privacy policy accepted is an act, not a setting.
    ///
    /// A new preference is exported unless it is one of these. That is the rule
    /// the test enforces, so forgetting is a red test and not a phone that
    /// comes back from a restore with a setting quietly at its default.
    static let keysLeftOutOfTheBackup: Set<String> = [
        Key.biometricLock.rawValue,
        Key.lockMode.rawValue,
        Key.keychainEncryption.rawValue,
        Key.jailbreakWarningAcknowledged.rawValue,
        Key.securityReminderDismissed.rawValue,
        Key.privacyPolicyAccepted.rawValue,
    ]

    /// Snapshot of the backup-eligible settings: everything stored except
    /// ``keysLeftOutOfTheBackup``.
    ///
    /// Every key is always written, using the same default the getters fall back
    /// to. Otherwise a restore could only ever affect settings the user had
    /// already changed.
    func exportSettings() -> [String: Any] {
        [
            "confirm_exit": confirmExit,
            "lock_timeout_seconds": lockTimeoutSeconds,
            "invert_terminal_scroll": invertTerminalScroll,
            "night_mode": nightMode.rawValue,
            "allow_screenshots": allowScreenshots,
            "scrollback_lines": scrollbackLines,
            "terminal_font_size": terminalFontSize,
            "keep_screen_on": keepScreenOn,
            "terminal_color_scheme": terminalColorScheme.rawValue,
            "history_suggestions": historySuggestions,
            "tap_is_click": tapIsClick,
            "suggestions_bar_sticky": suggestionsBarSticky,
            "double_tap_action": doubleTapAction.rawValue,
            "host_sort_mode": hostSortMode.rawValue,
            "extra_bar_selected": extraBarSelectedID,
            "extra_bar_custom": ExtraBarJSON.encodeAll(customExtraBars),
            "extra_keys_bar_pinned": extraKeysBarPinned,
            "mosh_session_minutes": moshSessionMinutes,
            "terminal_bar_auto_hide": terminalBarAutoHide,
            "terminal_hide_status_bar": terminalHideStatusBar,
            "sftp_sort_dirs_first": sftpSortDirsFirst,
        ]
    }

    /// Applies a snapshot produced by ``exportSettings()``, on either platform.
    /// Missing keys are left untouched; bounded values are clamped by the
    /// setters, which guards against hand-edited backups.
    func importSettings(_ object: [String: Any]) {
        if let value = object["confirm_exit"] as? Bool { confirmExit = value }
        if let value = object["lock_timeout_seconds"] as? Int { lockTimeoutSeconds = value }
        if let value = object["invert_terminal_scroll"] as? Bool { invertTerminalScroll = value }
        if let value = object["night_mode"] as? Int { nightMode = NightMode(rawValue: value) ?? .followSystem }
        if let value = object["allow_screenshots"] as? Bool { allowScreenshots = value }
        if let value = object["scrollback_lines"] as? Int { scrollbackLines = value }
        if let value = object["terminal_font_size"] as? Int { terminalFontSize = value }
        if let value = object["keep_screen_on"] as? Bool { keepScreenOn = value }
        if let value = object["terminal_color_scheme"] as? Int {
            terminalColorScheme = TerminalColorScheme(rawValue: value) ?? .dark
        }
        if let value = object["history_suggestions"] as? Bool { historySuggestions = value }
        if let value = object["tap_is_click"] as? Bool { tapIsClick = value }
        if let value = object["suggestions_bar_sticky"] as? Bool { suggestionsBarSticky = value }
        if let value = object["double_tap_action"] as? Int {
            doubleTapAction = DoubleTapAction(rawValue: value) ?? .none
        }
        if let value = object["host_sort_mode"] as? Int { hostSortMode = HostSort.mode(for: value) }
        // Custom bars replace the local set — they carry their own ids — and a
        // selected id that resolves to nothing falls back to the standard
        // preset at read time, so an unknown id is stored as it came.
        if let value = object["extra_bar_custom"] as? [Any] { customExtraBars = ExtraBarJSON.decodeAll(value) }
        if let value = object["extra_bar_selected"] as? String { extraBarSelectedID = value }
        if let value = object["extra_keys_bar_pinned"] as? Bool { extraKeysBarPinned = value }
        if let value = object["mosh_session_minutes"] as? Int { moshSessionMinutes = value }
        if let value = object["terminal_bar_auto_hide"] as? Bool { terminalBarAutoHide = value }
        if let value = object["terminal_hide_status_bar"] as? Bool { terminalHideStatusBar = value }
        if let value = object["sftp_sort_dirs_first"] as? Bool { sftpSortDirsFirst = value }
    }
}
