// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import SSHBorg

/// What a path typed into the SFTP bar means. The cases are Android's
/// `SftpPathsTest`, so both apps go to the same place for the same keystrokes.
final class SFTPPathsTests: XCTestCase {

    private func resolve(_ input: String, cwd: String = "/home/alice", home: String = "/home/alice") -> String? {
        SFTPPaths.resolve(input, cwd: cwd, home: home)
    }

    func testAnAbsolutePathIsItself() {
        XCTAssertEqual(resolve("/etc/ssh"), "/etc/ssh")
    }

    func testABareNameHangsOffTheFolderYouAreIn() {
        XCTAssertEqual(resolve("Documents"), "/home/alice/Documents")
        XCTAssertEqual(resolve("a/b"), "/home/alice/a/b")
        XCTAssertEqual(resolve("x", cwd: "/"), "/x")
    }

    func testDotDotGoesUpAndStopsAtTheRoot() {
        XCTAssertEqual(resolve(".."), "/home")
        XCTAssertEqual(resolve("../.."), "/")
        XCTAssertEqual(resolve("../../../../.."), "/")
        XCTAssertEqual(resolve("/home/alice/../../etc"), "/etc")
    }

    func testASingleDotIsWhereYouAlreadyAre() {
        XCTAssertEqual(resolve("."), "/home/alice")
        XCTAssertEqual(resolve("./x"), "/home/alice/x")
    }

    func testATildeIsTheHomeTheConnectionOpenedIn() {
        XCTAssertEqual(resolve("~", cwd: "/etc"), "/home/alice")
        XCTAssertEqual(resolve("~/.ssh", cwd: "/etc"), "/home/alice/.ssh")
        XCTAssertEqual(resolve("~", cwd: "/etc", home: "/"), "/")
        XCTAssertEqual(resolve("~/etc", cwd: "/", home: "/"), "/etc")
    }

    func testATildeAnywhereButTheFrontIsAName() {
        XCTAssertEqual(resolve("a~b"), "/home/alice/a~b")
        XCTAssertEqual(resolve("/tmp/~"), "/tmp/~")
    }

    func testSlashesAreTidiedRatherThanPassedOn() {
        XCTAssertEqual(resolve("//etc//ssh//"), "/etc/ssh")
        XCTAssertEqual(resolve("/"), "/")
        XCTAssertEqual(resolve("///"), "/")
    }

    func testTheWhitespaceAroundWhatWasTypedGoes() {
        XCTAssertEqual(resolve("  /etc  "), "/etc")
        XCTAssertEqual(resolve("x\n"), "/home/alice/x")
    }

    func testNothingTypedMeansNowhereToGo() {
        XCTAssertNil(resolve(""))
        XCTAssertNil(resolve("   "))
    }

    func testANulIsNotAPath() {
        XCTAssertNil(resolve("/etc/pass\u{0}wd"))
    }
}
