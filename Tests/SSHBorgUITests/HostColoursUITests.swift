// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// A host choosing the terminal's colours, seen on the whole screen: what the
/// unit tests cannot show is everything around the terminal — the container,
/// the space under the bars — which is drawn by the app, not by SwiftTerm.
///
/// Screenshots only, to be looked at; the colours themselves are asserted in
/// `HostColourTests`. Needs a host seeded by `scripts/dev/seed-live-host.py`.
final class HostColoursUITests: XCTestCase {

    func testAHostsBackgroundAndPaletteOnTheWholeScreen() throws {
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
        row.tap()
        let trust = app.buttons["Trust"].firstMatch
        if trust.waitForExistence(timeout: 15) { trust.tap() }

        let terminal = app.textViews.firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "no terminal view on screen")
        Thread.sleep(forTimeInterval: 6)
        terminal.tap()
        Thread.sleep(forTimeInterval: 1)

        // Background a dark blue, palette entry 1 green, the cursor orange,
        // then a line in colour 1 and a line in 196, which is xterm's pure red.
        app.typeText("printf '\\033]11;#204060\\a\\033]4;1;#00ff00\\a\\033]12;#ff8000\\a'; clear; "
                     + "printf '\\033[41m entry 1 \\033[0m \\033[48;5;196m 196 \\033[0m\\n'\n")
        Thread.sleep(forTimeInterval: 2)
        shot("50-host-colours-keyboard")

        app.typeText("cd /tmp\n")
        Thread.sleep(forTimeInterval: 2)
        shot("51-host-colours-after-cd")

        // Back to the theme, so the host is left as it was found.
        app.typeText("printf '\\033]111\\a\\033]104\\a\\033]112\\a'; exit\n")
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the host list did not come back after exit")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
