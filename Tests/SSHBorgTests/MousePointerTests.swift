// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit
import XCTest

@testable import SSHBorg

/// A real mouse's reports: which ones each mode wants, and the bytes they
/// make. Android's `5babda9` (#23). The recogniser itself needs a pointer,
/// which neither a unit test nor XCUITest on the simulator can produce; it is
/// for the phone, or an iPad with a mouse.
@MainActor
final class MousePointerTests: XCTestCase {

    private var terminal: TerminalView!
    private var recorder: Recorder!

    override func setUp() {
        super.setUp()
        terminal = SessionTerminalView.make(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        recorder = Recorder()
        terminal.terminalDelegate = recorder
    }

    func testEachModeWantsWhatXtermSendsForIt() {
        let kinds: [MousePointer.Kind] = [.press, .release, .drag, .hover]
        let table: [(Terminal.MouseMode, [Bool])] = [
            (.off, [false, false, false, false]),
            (.x10, [true, false, false, false]),
            (.vt200, [true, true, false, false]),
            (.buttonEventTracking, [true, true, true, false]),
            (.anyEvent, [true, true, true, true]),
        ]
        for (mode, wants) in table {
            XCTAssertEqual(kinds.map { MousePointer.modeWants($0, mode: mode) }, wants, "\(mode)")
        }
    }

    func testTheButtonsAreNumberedTheWayTheWireNumbersThem() {
        XCTAssertEqual(MousePointer.button(for: .primary), 0)
        XCTAssertEqual(MousePointer.button(for: .button(3)), 1)
        XCTAssertEqual(MousePointer.button(for: .secondary), 2)
        XCTAssertEqual(MousePointer.button(for: [.primary, .secondary]), 0, "the first button down wins")
        XCTAssertNil(MousePointer.button(for: []))
    }

    func testARightClickInSGR() {
        terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        send(.press, button: 2)
        send(.release, button: 2)
        // The release names button 0: SwiftTerm's encoder, see `MousePointer.send`.
        XCTAssertEqual(recorder.text, "\u{1b}[<2;5;3M\u{1b}[<0;5;3m")
    }

    func testADragIsReportedOnlyWhereTheModeAsksForMovement() {
        terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        send(.drag, button: 0)
        XCTAssertEqual(recorder.text, "", "?1000 wants buttons and nothing else")

        terminal.feed(text: "\u{1b}[?1002h")
        send(.drag, button: 0)
        XCTAssertEqual(recorder.text, "\u{1b}[<32;5;3M")
    }

    func testAHoverIsReportedOnlyUnderAnyEvent() {
        terminal.feed(text: "\u{1b}[?1002h\u{1b}[?1006h")
        send(.hover, button: 3)
        XCTAssertEqual(recorder.text, "", "?1002 moves only with a button held")

        terminal.feed(text: "\u{1b}[?1003h")
        send(.hover, button: 3)
        XCTAssertEqual(recorder.text, "\u{1b}[<35;5;3M")
    }

    func testTheModifiersRideOnTheReport() {
        terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        send(.press, button: 0, modifiers: [.shift, .control])
        XCTAssertEqual(recorder.text, "\u{1b}[<20;5;3M")
    }

    func testX10HasPressesOnly() {
        terminal.feed(text: "\u{1b}[?9h")
        send(.release, button: 0)
        XCTAssertEqual(recorder.text, "")
        send(.press, button: 2)
        XCTAssertEqual(Array(recorder.sent), [0x1b, 0x5b, 0x4d, 34, 37, 35])
    }

    /// Without it a pointer's click arrives dressed as a finger, with no
    /// button to tell a right click from a left one.
    func testTheAppAsksForPointerTouches() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIApplicationSupportsIndirectInputEvents") as? Bool, true)
    }

    private func send(_ kind: MousePointer.Kind, button: Int, modifiers: UIKeyModifierFlags = []) {
        MousePointer.send(kind, button: button, cell: (col: 4, row: 2, x: 40, y: 30),
                          modifiers: modifiers, to: terminal.getTerminal())
    }
}

private final class Recorder: TerminalViewDelegate {
    private(set) var sent = Data()
    var text: String { String(decoding: sent, as: UTF8.self) }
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
