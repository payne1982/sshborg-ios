// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

final class AppPreferencesTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferences: AppPreferences!

    override func setUpWithError() throws {
        suiteName = "AppPreferencesTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        preferences = AppPreferences(defaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The auto-hiding title bar travels since 1.4.0, as on Android since
    /// `687bfb9`. It was out while Android left it out; Android found that was
    /// an accident.
    func testTheTitleBarSettingIsInTheBackup() {
        preferences.terminalBarAutoHide = false
        XCTAssertEqual(preferences.exportSettings()["terminal_bar_auto_hide"] as? Bool, false)

        preferences.importSettings(["terminal_bar_auto_hide": true])
        XCTAssertTrue(preferences.terminalBarAutoHide)
    }

    /// Android's question, asked of every key this class stores: is it in the
    /// backup, or on the list of keys left out on purpose? Three settings went
    /// several releases without travelling on Android before anyone asked.
    /// Adding a preference and forgetting the backup turns this red.
    func testEveryStoredKeyIsExportedOrLeftOutOnPurpose() {
        let exported = Set(preferences.exportSettings().keys)
        let leftOut = AppPreferences.keysLeftOutOfTheBackup

        XCTAssertEqual(
            AppPreferences.storedKeys.subtracting(exported).subtracting(leftOut), [],
            "stored, but neither exported nor left out on purpose"
        )
        XCTAssertEqual(leftOut.intersection(exported), [], "left out, and exported anyway")
        XCTAssertEqual(leftOut.subtracting(AppPreferences.storedKeys), [], "a stale name on the left-out list")
    }

    /// The backup file is written by ``BackupService`` through
    /// ``BackupArchive/Settings``, a second list of the same keys. It has to
    /// say exactly what ``AppPreferences/exportSettings()`` says.
    func testTheBackupFileCarriesTheSameKeysAsTheExport() async throws {
        let database = try AppDatabase.makeInMemory()
        let service = BackupService(
            hosts: HostRepository(database),
            groups: HostGroupRepository(database),
            keys: SSHKeyRepository(database),
            preferences: preferences
        )
        let data = try await service.export().jsonData()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let settings = try XCTUnwrap(root["settings"] as? [String: Any])

        XCTAssertEqual(Set(settings.keys), Set(preferences.exportSettings().keys))
    }

    /// One hour is the floor and the default, a day the ceiling: a stored or
    /// hand-edited value outside them is brought back inside.
    func testTheMoshSessionTimeoutIsClamped() {
        XCTAssertEqual(preferences.moshSessionMinutes, 60)
        preferences.moshSessionMinutes = 5
        XCTAssertEqual(preferences.moshSessionMinutes, 60)
        preferences.moshSessionMinutes = 480
        XCTAssertEqual(preferences.moshSessionMinutes, 480)
        preferences.moshSessionMinutes = 100_000
        XCTAssertEqual(preferences.moshSessionMinutes, 24 * 60)
    }

    /// These defaults are part of the cross-platform contract: a fresh install
    /// must behave identically on both platforms.
    func testDefaultsMatchAndroid() {
        XCTAssertEqual(preferences.lockMode, AppPreferences.LockMode.none)
        XCTAssertFalse(preferences.keychainEncryption)
        XCTAssertFalse(preferences.confirmExit)
        XCTAssertEqual(preferences.lockTimeoutSeconds, 60)
        XCTAssertFalse(preferences.jailbreakWarningAcknowledged)
        XCTAssertFalse(preferences.invertTerminalScroll)
        XCTAssertEqual(preferences.nightMode, .followSystem)
        XCTAssertFalse(preferences.allowScreenshots)
        XCTAssertEqual(preferences.scrollbackLines, 2000)
        XCTAssertEqual(preferences.terminalFontSize, 13)
        XCTAssertFalse(preferences.keepScreenOn)
        XCTAssertTrue(preferences.terminalBarAutoHide)
        XCTAssertEqual(preferences.terminalColorScheme, .dark)
        XCTAssertEqual(preferences.doubleTapAction, .none)
        XCTAssertTrue(preferences.historySuggestions)
        XCTAssertFalse(preferences.suggestionsBarSticky)
        XCTAssertTrue(preferences.sftpSortDirsFirst)
        XCTAssertEqual(preferences.moshSessionMinutes, 60)
        XCTAssertFalse(preferences.terminalHideStatusBar)
        XCTAssertFalse(preferences.securityReminderDismissed)
        XCTAssertFalse(preferences.privacyPolicyAccepted)
        XCTAssertEqual(preferences.extraBarSelectedID, ExtraBarPresets.standardID)
        XCTAssertTrue(preferences.customExtraBars.isEmpty)
    }

    /// The raw values are written verbatim into the shared backup, so they must
    /// stay pinned to Android's `AppCompatDelegate` constants.
    func testNightModeRawValuesMatchAppCompat() {
        XCTAssertEqual(AppPreferences.NightMode.followSystem.rawValue, -1)
        XCTAssertEqual(AppPreferences.NightMode.light.rawValue, 1)
        XCTAssertEqual(AppPreferences.NightMode.dark.rawValue, 2)
    }

    func testValuesPersistToUserDefaults() {
        preferences.terminalFontSize = 18
        preferences.nightMode = .dark

        // A second instance over the same store must see the written values.
        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.terminalFontSize, 18)
        XCTAssertEqual(reloaded.nightMode, .dark)
    }

    // MARK: - Clamping

    func testFontSizeIsClamped() {
        preferences.terminalFontSize = 1
        XCTAssertEqual(preferences.terminalFontSize, AppPreferences.Limits.minTerminalFontSize)

        preferences.terminalFontSize = 999
        XCTAssertEqual(preferences.terminalFontSize, AppPreferences.Limits.maxTerminalFontSize)
    }

    func testScrollbackAndTimeoutAreClamped() {
        preferences.scrollbackLines = 0
        XCTAssertEqual(preferences.scrollbackLines, 100)

        // What a backup could ask for before Android's `2fbe933`: two billion
        // lines, spent the moment a terminal opens.
        preferences.scrollbackLines = Int(Int32.max)
        XCTAssertEqual(preferences.scrollbackLines, 50_000)

        preferences.lockTimeoutSeconds = -5
        XCTAssertEqual(preferences.lockTimeoutSeconds, 0)
    }

    // MARK: - Backup

    func testExportContainsExactlyTheAndroidKeys() {
        let exported = preferences.exportSettings()
        XCTAssertEqual(
            Set(exported.keys),
            [
                "confirm_exit",
                "lock_timeout_seconds",
                "invert_terminal_scroll",
                "night_mode",
                "allow_screenshots",
                "scrollback_lines",
                "terminal_font_size",
                "keep_screen_on",
                "terminal_color_scheme",
                "history_suggestions",
                "suggestions_bar_sticky",
                "double_tap_action",
                "host_sort_mode",
                "extra_bar_selected",
                "extra_bar_custom",
                "extra_keys_bar_pinned",
                "mosh_session_minutes",
                "terminal_bar_auto_hide",
                "terminal_hide_status_bar",
                "sftp_sort_dirs_first",
                "tap_is_click",
            ]
        )
    }

    /// Security gates and one-time acknowledgements must never travel in a backup.
    func testExportExcludesSecurityGates() {
        let keys = Set(preferences.exportSettings().keys)
        XCTAssertFalse(keys.contains("biometric_lock"))
        XCTAssertFalse(keys.contains("keystore_encryption"))
        XCTAssertFalse(keys.contains("root_warning_acknowledged"))
        XCTAssertFalse(keys.contains("security_reminder_dismissed"))
        XCTAssertFalse(keys.contains("privacy_policy_accepted"))
    }

    func testExportImportRoundTrip() throws {
        preferences.confirmExit = true
        preferences.lockTimeoutSeconds = 300
        preferences.invertTerminalScroll = true
        preferences.nightMode = .light
        preferences.scrollbackLines = 5000
        preferences.terminalFontSize = 20
        preferences.keepScreenOn = true
        preferences.terminalColorScheme = .followApp
        preferences.historySuggestions = false
        preferences.suggestionsBarSticky = true
        preferences.doubleTapAction = .tabTwice
        preferences.moshSessionMinutes = 240
        preferences.terminalBarAutoHide = false
        preferences.terminalHideStatusBar = true
        preferences.sftpSortDirsFirst = false

        let exported = preferences.exportSettings()

        let fresh = try makeScratchPreferences(suffix: "fresh")
        fresh.importSettings(exported)

        XCTAssertTrue(fresh.confirmExit)
        XCTAssertEqual(fresh.lockTimeoutSeconds, 300)
        XCTAssertTrue(fresh.invertTerminalScroll)
        XCTAssertEqual(fresh.nightMode, .light)
        XCTAssertEqual(fresh.scrollbackLines, 5000)
        XCTAssertEqual(fresh.terminalFontSize, 20)
        XCTAssertTrue(fresh.keepScreenOn)
        XCTAssertEqual(fresh.terminalColorScheme, .followApp)
        XCTAssertFalse(fresh.historySuggestions)
        XCTAssertTrue(fresh.suggestionsBarSticky)
        XCTAssertEqual(fresh.doubleTapAction, .tabTwice)
        XCTAssertEqual(fresh.moshSessionMinutes, 240)
        XCTAssertFalse(fresh.terminalBarAutoHide)
        XCTAssertTrue(fresh.terminalHideStatusBar)
        XCTAssertFalse(fresh.sftpSortDirsFirst)
    }

    // MARK: - The extra-key bar

    /// A bar the user built is a small structure, not a scalar, and it is the
    /// only setting that is. It has to survive the same trip as the rest.
    func testCustomBarsAndTheChosenOneRoundTrip() throws {
        let mine = ExtraBar(
            id: "custom:round-trip",
            name: "Mine",
            rows: [
                ExtraBarRow(keys: [.special(.esc), .text("ls -la\\n", label: "ll")], fit: true),
                ExtraBarRow(keys: [.action(.switchBar)], fit: false),
            ],
            fontScale: .large
        )
        preferences.customExtraBars = [mine]
        preferences.extraBarSelectedID = mine.id

        let exported = preferences.exportSettings()
        let data = try JSONSerialization.data(withJSONObject: exported)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let fresh = try makeScratchPreferences(suffix: "bars")
        fresh.importSettings(decoded)

        XCTAssertEqual(fresh.customExtraBars, [mine])
        XCTAssertEqual(fresh.extraBar, mine)
    }

    /// Bars replace rather than merge: they carry their own ids, and adding an
    /// imported list to a local one would double every bar the two share.
    func testImportingBarsReplacesTheLocalSet() {
        preferences.customExtraBars = [
            ExtraBar(id: "custom:old", name: "Old", rows: [ExtraBarRow(keys: [.special(.tab)])]),
        ]

        preferences.importSettings([
            "extra_bar_custom": ExtraBarJSON.encodeAll([
                ExtraBar(id: "custom:new", name: "New", rows: [ExtraBarRow(keys: [.special(.esc)])]),
            ]),
        ])

        XCTAssertEqual(preferences.customExtraBars.map(\.id), ["custom:new"])
    }

    /// A backup can name a bar this device does not have — deleted here, or
    /// never restored. The stored id is left as it came and the terminal draws
    /// the standard preset, rather than the app rewriting the user's choice
    /// behind their back.
    func testAChosenBarThatIsNotThereFallsBackWithoutLosingTheChoice() {
        preferences.extraBarSelectedID = "custom:absent"

        XCTAssertEqual(preferences.extraBar.id, ExtraBarPresets.standardID)
        XCTAssertEqual(preferences.extraBarSelectedID, "custom:absent")
    }

    func testTheChosenBarIsFoundAmongPresetsAndCustomAlike() {
        preferences.extraBarSelectedID = ExtraBarPresets.natural2ID
        XCTAssertEqual(preferences.extraBar, ExtraBarPresets.natural2)

        let mine = ExtraBar(id: "custom:mine", name: "Mine", rows: [ExtraBarRow(keys: [.action(.pin)])])
        preferences.customExtraBars = [mine]
        preferences.extraBarSelectedID = mine.id
        XCTAssertEqual(preferences.extraBar, mine)
    }

    /// Custom bars come first in every picker, which is the order the terminal
    /// switch key and the settings list both show.
    func testTheUsersOwnBarsComeBeforeThePresets() {
        let mine = ExtraBar(id: "custom:mine", name: "Mine", rows: [ExtraBarRow(keys: [.action(.pin)])])
        preferences.customExtraBars = [mine]

        XCTAssertEqual(preferences.allExtraBars.first, mine)
        XCTAssertEqual(preferences.allExtraBars.count, ExtraBarPresets.all.count + 1)
    }

    /// The export must survive a trip through real JSON, which is how it reaches
    /// the other platform.
    func testExportIsJSONSerialisable() throws {
        let exported = preferences.exportSettings()
        XCTAssertTrue(JSONSerialization.isValidJSONObject(exported))

        let data = try JSONSerialization.data(withJSONObject: exported)
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        let fresh = try makeScratchPreferences(suffix: "json")
        fresh.importSettings(decoded)
        XCTAssertEqual(fresh.terminalFontSize, preferences.terminalFontSize)
    }

    /// A second, independent preference store, torn down with the test.
    private func makeScratchPreferences(suffix: String) throws -> AppPreferences {
        let name = "\(suiteName!).\(suffix)"
        let scratch = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { scratch.removePersistentDomain(forName: name) }
        return AppPreferences(defaults: scratch)
    }

    /// A hand-edited backup must not be able to push values out of range or set
    /// an enum to a value the app does not understand.
    func testImportSanitisesHostileValues() {
        preferences.importSettings([
            "terminal_font_size": 10_000,
            "scrollback_lines": -1,
            "lock_timeout_seconds": -60,
            "night_mode": 77,
            "terminal_color_scheme": 99,
            "double_tap_action": -3,
        ])

        XCTAssertEqual(preferences.terminalFontSize, AppPreferences.Limits.maxTerminalFontSize)
        XCTAssertEqual(preferences.scrollbackLines, AppPreferences.Limits.minScrollbackLines)
        XCTAssertEqual(preferences.lockTimeoutSeconds, 0)
        XCTAssertEqual(preferences.nightMode, .followSystem)
        XCTAssertEqual(preferences.terminalColorScheme, .dark)
        XCTAssertEqual(preferences.doubleTapAction, .none)
    }

    func testImportIgnoresMissingKeys() {
        preferences.terminalFontSize = 20
        preferences.importSettings(["confirm_exit": true])

        XCTAssertTrue(preferences.confirmExit)
        XCTAssertEqual(preferences.terminalFontSize, 20, "an absent key must leave the setting untouched")
    }

    // MARK: - App lock

    /// `lock_mode` replaced the older `biometric_lock` boolean. Someone who had
    /// the lock switched on must still have it after the update: silently
    /// dropping a security setting is worse than any migration bug, because
    /// nothing tells the user it happened.
    func testLockModeInheritsTheOldBiometricFlag() {
        defaults.set(true, forKey: "biometric_lock")
        XCTAssertEqual(preferences.lockMode, .biometric)

        // And once the new key is written, it is the one that counts.
        preferences.lockMode = .device
        XCTAssertEqual(preferences.lockMode, .device)
    }

    func testLockModeIsNoneWhenTheOldFlagWasOff() {
        defaults.set(false, forKey: "biometric_lock")
        XCTAssertEqual(preferences.lockMode, AppPreferences.LockMode.none)
    }

    /// The raw values are stored and read by the Android build, so they are part
    /// of the contract rather than an implementation detail.
    func testLockModeRawValuesMatchAndroid() {
        XCTAssertEqual(AppPreferences.LockMode.none.rawValue, 0)
        XCTAssertEqual(AppPreferences.LockMode.biometric.rawValue, 1)
        XCTAssertEqual(AppPreferences.LockMode.device.rawValue, 2)
    }

    func testExtraKeysBarPinnedDefaultsToOff() {
        XCTAssertFalse(preferences.extraKeysBarPinned)
    }

}
