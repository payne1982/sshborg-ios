// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// A tap as a click, on a live host: the preference on, an application asking
/// for the mouse, and a tap that becomes a click and nothing else. Android's
/// `8efbaa3` (#23).
///
/// The far end is bash's `read`, with the mouse asked for in SGR's encoding;
/// the pty echoes whatever arrives meanwhile, so a click shows on screen as
/// `^[[<0;col;rowM^[[<0;col;rowm`. The screenshots are for looking at; what is
/// asserted is the keyboard, which a click must not raise.
///
/// Needs a host seeded by `scripts/dev/seed-live-host.py`.
final class TapAsClickUITests: XCTestCase {

    func testATapIsAClickWhileAnApplicationAsksAndTheKeyboardKeyIsTheWayBack() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        app.launchArguments += ["-tap_is_click", "YES"]
        // The standard bar, whatever earlier runs left selected: the editor's
        // own test duplicates bars and can leave a copy chosen, and a copy
        // made before this key existed does not have it. The argument domain
        // overrides the stored choice without touching it.
        app.launchArguments += ["-extra_bar_selected", "preset:standard"]
        app.launch()

        let label = ProcessInfo.processInfo.environment["SSHBORG_UITEST_HOST_LABEL"] ?? "test-host"
        let row = app.staticTexts[label].firstMatch
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("no host labelled '\(label)' in the list — seed one with scripts/dev/seed-live-host.py")
        }
        row.tap()
        let trust = app.buttons["Trust"].firstMatch
        if trust.waitForExistence(timeout: 15) { trust.tap() }

        let terminal = app.textViews.firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "no terminal view on screen")
        Thread.sleep(forTimeInterval: 6)

        // Nobody asking yet: the tap raises the keyboard, as it always has.
        terminal.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "a plain tap did not raise the keyboard")

        // `read -d q` and not `sleep`: the clicks are echoed as they come and
        // are taken off the line with the q that ends it, so none of them is
        // left for the shell to run as a command. And it ends when the test
        // says so, not on a clock: a slow run of XCUITest, whose queries on a
        // terminal can wait minutes, once outlived a 25-second timeout before
        // the first assertion. Five minutes is only the safety net.
        app.typeText("clear; printf '\\033[?1000h\\033[?1006h'; read -t 300 -rd q _; printf '\\033[?1006;1000l'; echo; echo MOUSE-OFF\n")
        Thread.sleep(forTimeInterval: 2)

        // Asking now: the switch on the bar is lit, and the keyboard key
        // stands beside the rows.
        let side = app.buttons["Hide keyboard"].firstMatch
        XCTAssertTrue(side.waitForExistence(timeout: 5), "no keyboard key beside the bar")
        let tapClick = app.buttons["Tap as click"].firstMatch
        XCTAssertTrue(tapClick.exists, "no tap-as-click key on the standard bar")
        XCTAssertTrue(tapClick.isSelected, "the preference did not reach the session's switch")
        shot("60-asking-keyboard-up")

        // Down with the keyboard: the bar must stay, because the way back is on it.
        side.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard did not go")
        // The same key, now saying it opens.
        let open = app.buttons["Show or hide keyboard"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5), "the bar went with the keyboard, and the way back with it")
        shot("61-asking-keyboard-down")

        // The tap is a click: no keyboard.
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "a tap that was a click raised the keyboard")
        shot("62-after-the-click")

        // The keyboard key brings it back.
        open.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard key did not open the keyboard")
        shot("63-keyboard-back")

        // Let the application go: the q ends the read, and MOUSE-OFF is printed.
        app.typeText("q\n")
        Thread.sleep(forTimeInterval: 2)
        shot("64-mouse-off")
        app.typeText("exit\n")
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the host list did not come back after exit")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
