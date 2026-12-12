// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SSHBorg

/// The copies the library hands over are ours to delete; a file picked in
/// Files is not, and these make sure the line between them holds.
final class PickedPhotoTests: XCTestCase {

    override func tearDown() {
        PickedPhoto.sweep()
        super.tearDown()
    }

    private func makeCopy(named name: String) throws -> URL {
        let folder = PickedPhoto.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data("pixels".utf8).write(to: url)
        return url
    }

    func testACopyIsRecognisedAndDiscardedWithItsFolder() throws {
        let url = try makeCopy(named: "IMG_0001.HEIC")
        XCTAssertTrue(PickedPhoto.isPicked(url))

        PickedPhoto.discard(url)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testAFileFromElsewhereIsNeverDeleted() throws {
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("picked-photos-lookalike-\(UUID().uuidString)")
        try Data("mine".utf8).write(to: elsewhere)
        defer { try? FileManager.default.removeItem(at: elsewhere) }

        XCTAssertFalse(PickedPhoto.isPicked(elsewhere))
        XCTAssertFalse(PickedPhoto.isPicked(PickedPhoto.folder))

        PickedPhoto.discard(elsewhere)

        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    func testTwoCopiesWithTheSameNameLiveSideBySide() throws {
        let first = try makeCopy(named: "IMG_0001.JPG")
        let second = try makeCopy(named: "IMG_0001.JPG")
        XCTAssertNotEqual(first, second)

        PickedPhoto.discard(first)

        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testTheSweepClearsWhateverIsLeft() throws {
        let url = try makeCopy(named: "clip.MOV")

        PickedPhoto.sweep()

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
