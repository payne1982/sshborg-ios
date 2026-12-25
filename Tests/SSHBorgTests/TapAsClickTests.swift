// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit
import XCTest

@testable import SSHBorg

/// A tap handed to the application as a click, when the session asks for it
/// and an application asks for the mouse. Android's `8efbaa3` (#23).
@MainActor
final class TapAsClickTests: XCTestCase {

    private var database: AppDatabase!
    private var session: TerminalSession!
    private var recorder: SentBytes!

    override func setUpWithError() throws {
        database = try AppDatabase.makeInMemory()
        session = TerminalSession(
            host: Host(label: "somewhere", hostname: "example.invalid", username: "someone"),
            hosts: HostRepository(database),
            keys: SSHKeyRepository(database)
        )
        session.terminalView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        recorder = SentBytes()
        session.terminalView.terminalDelegate = recorder
    }

    // MARK: - When a tap is a click

    func testBothHalvesAreNeeded() {
        XCTAssertFalse(session.tapWouldClick, "nothing switched on, nobody asking")

        session.tapAsClick = true
        XCTAssertFalse(session.mouseWanted)
        XCTAssertFalse(session.tapWouldClick, "the switch alone, with nobody asking for the mouse")

        session.terminalView.feed(text: "\u{1b}[?1000h")
        XCTAssertTrue(session.mouseWanted, "SwiftTerm's mode change did not reach the session")
        XCTAssertTrue(session.divertsTap)
        XCTAssertTrue(session.tapWouldClick)

        session.tapAsClick = false
        XCTAssertFalse(session.tapWouldClick, "an application asking, with the switch off")

        session.tapAsClick = true
        // htop's way out: two modes in one sequence.
        session.terminalView.feed(text: "\u{1b}[?1006;1000l")
        XCTAssertFalse(session.mouseWanted, "the application let the mouse go")
        XCTAssertFalse(session.tapWouldClick)
    }

    /// A tap with a selection up dismisses it, as on Android.
    func testASelectionKeepsTheTap() {
        session.tapAsClick = true
        session.terminalView.feed(text: "hello\r\n\u{1b}[?1000h")
        session.terminalView.selectAll(nil)
        XCTAssertFalse(session.tapWouldClick)
    }

    /// Scrolled back into the history, the cell under the finger is not the
    /// one the far end believes is there.
    func testAViewScrolledBackKeepsTheTap() {
        session.tapAsClick = true
        session.terminalView.feed(text: String(repeating: "line\r\n", count: 200) + "\u{1b}[?1000h")
        XCTAssertTrue(session.tapWouldClick)
        session.terminalView.scroll(toPosition: 0)
        XCTAssertFalse(session.tapWouldClick)
    }

    // MARK: - What is sent

    /// The left button pressed and let go at the cell tapped, in the encoding
    /// the application asked for: SGR's numbers here.
    func testAClickIsAPressAndAReleaseAtTheCell() {
        session.terminalView.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        let terminal = session.terminalView
        let cols = terminal.getTerminal().cols
        let rows = terminal.getTerminal().rows
        let cell = CGSize(width: terminal.bounds.width / CGFloat(cols), height: terminal.bounds.height / CGFloat(rows))

        TerminalTouchHandling.click(
            at: CGPoint(x: cell.width * 4.5, y: cell.height * 2.5 + terminal.bounds.minY), in: terminal
        )

        XCTAssertEqual(String(decoding: recorder.sent, as: UTF8.self), "\u{1b}[<0;5;3M\u{1b}[<0;5;3m")
    }

    /// X10 has no releases: a press, and nothing after it.
    func testX10GetsOnlyAPress() {
        session.terminalView.feed(text: "\u{1b}[?9h")
        TerminalTouchHandling.click(at: CGPoint(x: 1, y: session.terminalView.bounds.minY + 1), in: session.terminalView)
        XCTAssertEqual(Array(recorder.sent), [0x1b, 0x5b, 0x4d, 32, 33, 33])
    }

    // MARK: - SwiftTerm's own taps

    /// SwiftTerm's single, double and triple taps click whenever this is on and
    /// an application asks for the mouse; off, they keep their own jobs.
    func testSwiftTermsTapsNeverClick() {
        XCTAssertFalse(session.terminalView.allowMouseReporting)
        XCTAssertNotNil(TerminalTouchHandling.swiftTermSingleTap(on: session.terminalView),
                        "SwiftTerm no longer has the tap this keeps from beginning")
    }

    // MARK: - The bar and the preference

    func testTheSwitchIsOnTheStandardBarBeforeTheFunctionKeysAndNowhereElse() throws {
        let keys = ExtraBarPresets.standard.rows[0].keys
        let index = try XCTUnwrap(keys.firstIndex(of: .action(.tapClick)))
        XCTAssertEqual(keys[index - 1], .action(.pin))
        XCTAssertEqual(keys[index + 1], .special(.f1))

        for bar in [ExtraBarPresets.natural, ExtraBarPresets.natural2, ExtraBarPresets.minimal] {
            XCTAssertFalse(bar.rows.flatMap(\.keys).contains(.action(.tapClick)), bar.id)
        }
        for bar in [ExtraBarPresets.standard, ExtraBarPresets.natural, ExtraBarPresets.natural2, ExtraBarPresets.minimal] {
            XCTAssertFalse(bar.rows.flatMap(\.keys).contains(.action(.disconnect)),
                           "\(bar.id) ends the session without asking")
        }
    }

    /// A bar built on Android with the two new keys keeps them here.
    func testAnAndroidBarKeepsItsNewKeys() throws {
        let json = #"[{"id":"\#(ExtraBar.customPrefix)mine","name":"Mine","rows":[{"fit":false,"keys":[{"k":"action","v":"TAP_CLICK"},{"k":"action","v":"DISCONNECT"}]}]}]"#
        let bars = ExtraBarJSON.decodeAll(json)
        XCTAssertEqual(bars.first?.rows.first?.keys, [.action(.tapClick), .action(.disconnect)])
    }

    func testANewTabStartsFromThePreference() throws {
        let off = SessionManager(tapIsClick: { false })
        XCTAssertFalse(off.open(host: host, hosts: HostRepository(database), keys: SSHKeyRepository(database)).tapAsClick)
        let on = SessionManager(tapIsClick: { true })
        XCTAssertTrue(on.open(host: host, hosts: HostRepository(database), keys: SSHKeyRepository(database)).tapAsClick)
    }

    func testThePreferenceIsOffByDefaultAndTravels() throws {
        let suite = "tap-as-click-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults)

        XCTAssertFalse(preferences.tapIsClick)
        preferences.tapIsClick = true
        XCTAssertEqual(preferences.exportSettings()["tap_is_click"] as? Bool, true)
        preferences.importSettings(["tap_is_click": false])
        XCTAssertFalse(preferences.tapIsClick)
    }

    private var host: Host { Host(label: "somewhere", hostname: "example.invalid", username: "someone") }
}

/// What the terminal sent back to the host.
private final class SentBytes: TerminalViewDelegate {
    private(set) var sent = Data()
    func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
