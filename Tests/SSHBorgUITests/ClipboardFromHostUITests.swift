// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// `OSC 52` end to end: the switch in the host editor, a real server sending
/// the sequence, the notice, and its Disable. Android's `ClipboardFromHostTest`.
///
/// What lands on the pasteboard is the unit tests' business
/// (`ClipboardOscTests`): reading another app's pasteboard from the test runner
/// raises iOS's paste prompt. This checks what only the whole app can show —
/// that the editor's switch reaches a session, that the person is told, and
/// that Disable is written back to the host.
///
/// Needs a host that answers, seeded by `scripts/dev/seed-live-host.py`; with
/// none in the list the test skips.
final class ClipboardFromHostUITests: XCTestCase {

    func testAHostAllowedTheClipboardIsAnnouncedAndCanBeStopped() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        app.launch()

        let label = ProcessInfo.processInfo.environment["SSHBORG_UITEST_HOST_LABEL"] ?? "test-host"
        let row = app.staticTexts[label].firstMatch
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("no host labelled '\(label)' in the list — seed one with scripts/dev/seed-live-host.py")
        }

        // Off for every host until somebody turns it on.
        setClipboardSwitch(on: true, for: row, in: app, expectingItWas: false)

        row.tap()
        let trust = app.buttons["Trust"].firstMatch
        if trust.waitForExistence(timeout: 15) { trust.tap() }

        let terminal = app.textViews.firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "no terminal view on screen")
        Thread.sleep(forTimeInterval: 6)
        terminal.tap()
        Thread.sleep(forTimeInterval: 1)

        // The payload is built by the server's own base64, so the test does not
        // depend on how XCUITest types a backslash-heavy string twice over.
        app.typeText("printf '\\033]52;c;%s\\a' \"$(printf osc52-from-the-server | base64)\"\n")

        let notice = app.otherElements["clipboard-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 15), "the clipboard changed without a word:\n\(app.debugDescription)")
        shot("40-clipboard-notice")

        let disable = app.buttons["clipboard-notice-disable"].firstMatch
        XCTAssertTrue(disable.exists)
        disable.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5), "Disable left the notice up")

        // Back to the list, and the switch must be off in the editor now.
        app.typeText("exit\n")
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the host list did not come back after exit")
        setClipboardSwitch(on: false, for: row, in: app, expectingItWas: false)
    }

    /// Opens the editor from the row's menu, checks where the switch stands,
    /// sets it, and saves.
    private func setClipboardSwitch(
        on: Bool,
        for row: XCUIElement,
        in app: XCUIApplication,
        expectingItWas was: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        row.press(forDuration: 1.2)
        let edit = app.buttons["Edit"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 10), "no Edit in the host menu", file: file, line: line)
        edit.tap()

        let toggle = app.switches["host-clipboard-write"].firstMatch
        var swipes = 0
        while !(toggle.exists && toggle.isHittable) && swipes < 10 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(toggle.exists, "no clipboard switch in the editor:\n\(app.debugDescription)", file: file, line: line)
        shot(on ? "39-editor-switch" : "41-editor-switch-after-disable")

        let isOn = (toggle.value as? String) == "1"
        XCTAssertEqual(isOn, was, "the clipboard switch was not where it should be", file: file, line: line)
        if isOn != on {
            // The switch itself, not the row: the row's label is two lines and a
            // tap in its middle can land on the text.
            toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        }

        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the editor did not close", file: file, line: line)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
