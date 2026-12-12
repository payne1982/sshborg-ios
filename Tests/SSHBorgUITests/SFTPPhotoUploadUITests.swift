// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

/// Upload from the photo library, which the Files picker cannot reach.
///
/// Walks the submenu — Actions → Upload → Photos or Compatible photos —
/// through the system's photo picker, sends the newest picture in the
/// simulator's library, checks what arrives, and deletes it again so the
/// server is left as it was found.
///
/// The simulator's newest sample picture is a HEIC (`IMG_0111.heic` on the
/// 26.5 runtime), which is what makes the pair meaningful: "Photos" has to
/// deliver it as it is, and "Compatible photos" has to come out of iOS as a
/// JPEG — converted by iOS, never by us.
///
/// Needs a seeded host, like the other live tests here, and skips without one
/// or without any photo in the simulator's library.
final class SFTPPhotoUploadUITests: XCTestCase {

    func testAPhotoArrivesAsItIsInTheLibrary() throws {
        let name = try upload(from: "Photos")
        XCTAssertTrue(name.lowercased().hasSuffix(".heic"), "expected the HEIC original, got \(name)")
    }

    func testACompatiblePhotoArrivesAsAJPEGThatIOSMade() throws {
        let name = try upload(from: "Compatible photos")
        let lowered = name.lowercased()
        XCTAssertTrue(
            lowered.hasSuffix(".jpg") || lowered.hasSuffix(".jpeg"),
            "expected iOS's JPEG, got \(name)"
        )
    }

    /// Sends the newest library picture through the given submenu item and
    /// returns the name it arrived under. Deletes it afterwards, and checks
    /// that the delete happened.
    private func upload(from source: String) throws -> String {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += ["-SSHBorgDisableLock"]
        app.launchArguments += ["-security_reminder_dismissed", "YES", "-privacy_policy_accepted", "YES"]
        app.launch()

        let environment = ProcessInfo.processInfo.environment
        let label = environment["SSHBORG_UITEST_EDITOR_HOST"] ?? "editor-target"

        let host = app.staticTexts[label].firstMatch
        guard host.waitForExistence(timeout: 15) else {
            throw XCTSkip("no host labelled '\(label)' in the list — seed one with scripts/dev/seed-live-host.py")
        }
        host.press(forDuration: 1.2)
        let files = app.buttons["Files"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 10), "no Files item in the host menu")
        files.tap()

        let trust = app.buttons["Trust"].firstMatch
        if trust.waitForExistence(timeout: 8) { trust.tap() }

        let file = environment["SSHBORG_UITEST_EDITOR_FILE"] ?? "sshborg-editor-sample.conf"
        let known = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@", file))
            .firstMatch
        guard known.waitForExistence(timeout: 45) else {
            throw XCTSkip("the listing never arrived, or '\(file)' is not in that home directory")
        }

        // Anything already there under a library name would make the checks
        // below prove nothing, and the clean-up below unsafe.
        let libraryRows = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'IMG_'"))
        guard libraryRows.count == 0 else {
            throw XCTSkip("IMG_ files are already in that home directory; this test needs it without them")
        }

        app.buttons["Actions"].firstMatch.tap()
        let upload = app.buttons["Upload"].firstMatch
        XCTAssertTrue(upload.waitForExistence(timeout: 5), "no Upload item in the Actions menu")
        upload.tap()

        // The submenu, with all three sources in it.
        let item = app.buttons[source].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Upload is not a submenu with \(source) in it")
        XCTAssertTrue(app.buttons["Files"].exists, "no Files source in the submenu")
        XCTAssertTrue(app.buttons["Photos"].exists, "no Photos source in the submenu")
        XCTAssertTrue(app.buttons["Compatible photos"].exists, "no Compatible photos source in the submenu")
        shot("60-upload-submenu")
        item.tap()

        // The picker runs in another process but shows up in this app's tree.
        // Its thumbnails carry this identifier; a bare `images.firstMatch`
        // found a chevron of our own path bar while the picker was loading.
        let picture = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        guard picture.waitForExistence(timeout: 20) else {
            shot("61-picker-empty")
            throw XCTSkip("the photo picker showed no pictures — the simulator's library is empty")
        }
        shot("61-picker")
        // Being another process's, the thumbnails cannot be hit-tested by
        // XCTest ("not hittable") even when they are plainly on screen. A tap
        // at their coordinates goes through all the same.
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // "Done" on iOS 26, "Add" on earlier ones.
        let done = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Add'}")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "no Done button in the picker")
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        let row = libraryRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), "no IMG_ row after the upload:\n\(app.debugDescription)")
        shot("62-after-upload")
        // A row's label is the name joined to its size and date.
        let arrived = String(row.label.split(separator: ",").first ?? "")

        // Clean up, and make sure it happened: a picture left behind would
        // make the next run skip.
        row.tap()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 10), "no Delete in the row's menu")
        delete.tap()
        let confirm = app.alerts.buttons["Delete"].firstMatch
        if confirm.waitForExistence(timeout: 5) { confirm.tap() }
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: row)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 20), .completed, "\(arrived) was not deleted")

        return arrived
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
