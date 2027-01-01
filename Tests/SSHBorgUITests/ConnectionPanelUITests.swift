// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// The title bar's ⋮ and the panel it opens, on a live host. Screenshots to be
/// looked at; the rows themselves are `ConnectionPanelTests`'.
///
/// Needs a host seeded by `scripts/dev/seed-live-host.py`.
final class ConnectionPanelUITests: XCTestCase {

    func testTheOverflowOpensWhatTheConnectionSettledOn() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        // The bar stays down, so the ⋮ is there to press.
        app.launchArguments += ["-terminal_bar_auto_hide", "NO"]
        app.launch()

        let label = ProcessInfo.processInfo.environment["SSHBORG_UITEST_HOST_LABEL"] ?? "test-host"
        let row = app.staticTexts[label].firstMatch
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("no host labelled '\(label)' in the list — seed one with scripts/dev/seed-live-host.py")
        }
        row.tap()
        let trust = app.buttons["Trust"].firstMatch
        if trust.waitForExistence(timeout: 15) { trust.tap() }
        Thread.sleep(forTimeInterval: 6)

        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "no ⋮ in the title bar:\n\(app.debugDescription)")
        shot("70-title-bar")
        more.tap()

        let entry = app.buttons["Connection"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "no Connection entry in the menu")
        XCTAssertTrue(entry.isEnabled, "the entry is still disabled after the handshake")
        entry.tap()

        XCTAssertTrue(app.staticTexts["Key exchange"].firstMatch.waitForExistence(timeout: 5), "the panel did not open")
        XCTAssertTrue(app.staticTexts["Host key"].exists)
        XCTAssertTrue(app.staticTexts["Encryption"].exists)
        XCTAssertTrue(app.staticTexts["Integrity"].exists)
        shot("71-connection-panel")

        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Key exchange"].firstMatch.waitForNonExistence(timeout: 5))
    }

    /// The bar that retracts, which is the default: the ⋮ after the close, the
    /// title still centred, and the entry disabled until the handshake is over.
    /// Looked at while the session is still connecting — the bar stays down
    /// until then, and XCUITest's queries on a live terminal are slower than
    /// its three-second countdown.
    func testTheRetractingBarCarriesTheOverflowToo() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        app.launchArguments += ["-terminal_bar_auto_hide", "YES"]
        app.launch()

        let label = ProcessInfo.processInfo.environment["SSHBORG_UITEST_HOST_LABEL"] ?? "test-host"
        let row = app.staticTexts[label].firstMatch
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("no host labelled '\(label)' in the list — seed one with scripts/dev/seed-live-host.py")
        }
        row.tap()

        let more = app.buttons["terminal-bar-more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5), "no ⋮ in the retracting bar:\n\(app.debugDescription)")
        shot("72-retracting-bar")
        more.tap()
        let entry = app.buttons["Connection"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "no Connection entry")
        shot("73-retracting-bar-menu")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
