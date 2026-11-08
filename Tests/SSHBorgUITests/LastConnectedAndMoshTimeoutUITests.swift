// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// Photographs the two things 1.4.0 adds to screens people already use: the
/// "last connected" part of a host row, and the mosh timeout in Settings.
///
/// The unit tests pin the arithmetic and the words. Whether the time fits
/// beside the address, and the address gives way rather than the time, is a
/// question for eyes; so is whether the picker's value fits the row it shares
/// with a title and a subtitle.
///
/// The host list shows whatever the simulator holds. A host connected by an
/// earlier test carries the line; on an empty simulator there is nothing to
/// see, and the shot says so.
final class LastConnectedAndMoshTimeoutUITests: XCTestCase {

    private var app: XCUIApplication!

    private func launch() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        app.launch()
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testTheHostListAndTheMoshTimeoutRow() throws {
        launch()

        let gear = app.buttons["Settings"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 15), "no Settings button in the toolbar")
        attach("10-host-list")

        gear.tap()
        let row = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Mosh session timeout"))
            .firstMatch
        var swipes = 0
        while !row.isHittable && swipes < 8 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(row.isHittable, "the mosh timeout row never came on screen:\n\(app.debugDescription)")
        XCTAssertTrue(row.label.contains("1 hour"), "the default is not an hour: \(row.label)")
        attach("20-settings-mosh-timeout")

        row.tap()
        let day = app.buttons["24 hours"].firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 10), "the choices did not open:\n\(app.debugDescription)")
        attach("30-settings-mosh-timeout-open")
    }
}
