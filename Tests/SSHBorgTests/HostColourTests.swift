// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit
import XCTest

@testable import SSHBorg

/// The colours a host chooses with OSC 4, 10 and 11, and what the app's own
/// theme does to them. Android's `bd809ae`.
///
/// Read off the drawn terminal where it matters: the controls in
/// ``testTheMethodReadsTheThemeAndThePalette`` are what make the other pixels
/// believable.
@MainActor
final class HostColourTests: XCTestCase {

    private var window: UIWindow!
    private var terminal: TerminalView!
    private var colours: TerminalColours!

    private let hostBlue = [0x20, 0x40, 0x60]

    override func setUp() {
        super.setUp()
        terminal = SessionTerminalView.make(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        window.addSubview(terminal)
        window.isHidden = false
        colours = TerminalColours(terminal: terminal)
        colours.use(.dark)
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        colours = nil
        terminal = nil
        super.tearDown()
    }

    // MARK: - The bug

    /// SwiftUI runs the host view's update on every pass of the body around it,
    /// and a `cd` is one, because it changes the tab title. A pass with the
    /// theme unchanged must leave the host's background alone — before the fix
    /// it put the theme's back (`[0, 0, 0]`, measured 24/12/2026).
    func testASecondPassWithTheSameThemeKeepsTheHostsBackground() {
        host("\u{1b}]11;#204060\u{07}")
        XCTAssertEqual(rgb(terminal.getTerminal().backgroundColor), hostBlue, "OSC 11 did not take")

        colours.use(.dark)

        XCTAssertEqual(rgb(terminal.getTerminal().backgroundColor), hostBlue,
                       "the next SwiftUI pass threw the host's background away")
        XCTAssertEqual(pixel(x: 300, y: 220), hostBlue)
    }

    func testASecondPassWithTheSameThemeKeepsAPaletteEntry() {
        host("\u{1b}]4;1;#00ff00\u{07}\u{1b}[41m      \u{1b}[0m")
        XCTAssertEqual(pixel(x: 4, y: 4), [0x00, 0xff, 0x00])

        colours.use(.dark)

        XCTAssertEqual(pixel(x: 4, y: 4), [0x00, 0xff, 0x00], "the next SwiftUI pass threw the palette entry away")
    }

    // MARK: - A change of theme

    /// A phone turning dark at sunset must not throw away a scheme the host
    /// asked for: his call on Android, and the same here. What the host did not
    /// choose follows the theme.
    func testAChangeOfThemeKeepsWhatTheHostChoseAndMovesTheRest() {
        host("\u{1b}]11;#204060\u{07}\u{1b}]4;1;#00ff00;200;#ff00ff\u{07}")
        host("\u{1b}[41m  \u{1b}[48;5;200m  \u{1b}[102m  \u{1b}[0m")

        colours.use(.light)

        XCTAssertEqual(pixel(x: 300, y: 220), hostBlue, "the host's background went with the theme")
        XCTAssertEqual(pixel(x: 2, y: 4), [0x00, 0xff, 0x00], "palette entry 1 went with the theme")
        XCTAssertEqual(pixel(x: cell.width * 2 + 2, y: 4), [0xff, 0x00, 0xff], "entry 200 went with the theme")
        // Entry 10 differs between the two themes, which is what makes it the
        // one to look at. Asked as "nearer the light theme's than the dark
        // one's": with the host's background behind it the reading is a few
        // steps off the light value (0, 141, 0 for 0, 135, 0), and the dark
        // one is 85, 255, 85 — the question is which theme it follows.
        let drawn = pixel(x: cell.width * 4 + 2, y: 4)
        func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).map { abs($0 - $1) }.reduce(0, +) }
        XCTAssertLessThan(distance(drawn, rgb(TerminalPalette.light.ansi[10])),
                          distance(drawn, rgb(TerminalPalette.dark.ansi[10])),
                          "an entry nobody chose did not follow the theme: \(drawn)")
        XCTAssertEqual(rgb(terminal.getTerminal().foregroundColor), rgb(UIColor.toTerminal(TerminalPalette.light.foreground)),
                       "the default text colour nobody chose did not follow the theme")
    }

    /// 110 and 111, which SwiftTerm does not have, and 104, which it does: each
    /// puts the theme's colour back, and what it took back stays taken back
    /// after a change of theme.
    func testTheUndoSequencesPutTheThemeBackForGood() {
        host("\u{1b}]10;#ffff00\u{07}\u{1b}]11;#204060\u{07}\u{1b}]4;1;#00ff00\u{07}")

        host("\u{1b}]111\u{07}")
        XCTAssertEqual(rgb(terminal.getTerminal().backgroundColor), rgb(UIColor.toTerminal(TerminalPalette.dark.background)))
        host("\u{1b}]110\u{1b}\\")
        XCTAssertEqual(rgb(terminal.getTerminal().foregroundColor), rgb(UIColor.toTerminal(TerminalPalette.dark.foreground)))
        host("\u{1b}]104\u{07}\u{1b}[41m  \u{1b}[0m")
        XCTAssertEqual(pixel(x: 2, y: 4), rgb(TerminalPalette.dark.ansi[1]))
        XCTAssertTrue(colours.chosen.isEmpty, "\(colours.chosen)")

        colours.use(.light)
        XCTAssertEqual(pixel(x: 300, y: 220), rgb(UIColor.toTerminal(TerminalPalette.light.background)))
        XCTAssertEqual(pixel(x: 2, y: 4), rgb(TerminalPalette.light.ansi[1]))
    }

    /// A theme change that lands while the host's bytes stop in the middle of
    /// a sequence: feeding the choices back then would cut the sequence in two,
    /// so they wait for the chunk that finishes it.
    func testTheChoicesWaitForTheHostToFinishASequence() {
        host("\u{1b}]11;#204060\u{07}")
        host("\u{1b}[3")

        colours.use(.light)
        XCTAssertEqual(rgb(terminal.getTerminal().backgroundColor), rgb(UIColor.toTerminal(TerminalPalette.light.background)),
                       "fed in the middle of a CSI")

        host("1mred\u{1b}[0m")
        XCTAssertEqual(rgb(terminal.getTerminal().backgroundColor), hostBlue, "never given back")
        XCTAssertEqual(terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), "red",
                       "the host's own sequence was cut")
    }

    /// What the screen draws around the terminal is told the host's
    /// background while it stands, and nil once it is taken back — and
    /// nothing in between, since this runs after every chunk.
    func testTheSurroundingsAreToldOfTheHostsBackground() {
        var told: [[Int]?] = []
        colours.onScreenBackgroundChange = { colour in
            told.append(colour.map { self.rgb(UIColor.toTerminal($0)) })
        }
        host("plain text")
        host("\u{1b}]11;#204060\u{07}")
        host("more text")
        colours.use(.dark)
        host("\u{1b}]111\u{07}")
        XCTAssertEqual(told, [hostBlue, nil])
    }

    // MARK: - The cursor, OSC 12

    /// The host's cursor colour is the caret's — which SwiftTerm 1.20 alone
    /// never made it on iOS — it survives a change of theme, and 112 gives
    /// back the theme's, not SwiftTerm's own default.
    func testTheCursorColourStaysChosenUntil112() {
        host("\u{1b}]12;#ff8000\u{07}")
        XCTAssertEqual(components(terminal.caretColor), [0xff, 0x80, 0x00])

        colours.use(.light)
        XCTAssertEqual(components(terminal.caretColor), [0xff, 0x80, 0x00], "the theme took the host's cursor away")

        host("\u{1b}]112\u{07}")
        XCTAssertEqual(terminal.caretColor, TerminalPalette.light.caret, "112 gave back something other than the theme's caret")
        XCTAssertTrue(colours.chosen.isEmpty)
    }

    /// With no OSC 12 the cursor borrows the text colour, the host's when it
    /// chose one, at the caret's alpha; Android's `e9462323`.
    func testWithoutOSC12TheCursorFollowsTheHostsTextColour() {
        host("\u{1b}]10;#00ff00\u{07}")
        XCTAssertEqual(components(terminal.caretColor), [0x00, 0xff, 0x00])
        XCTAssertEqual(terminal.caretColor.cgColor.alpha, TerminalPalette.dark.caret.cgColor.alpha, accuracy: 0.01)

        host("\u{1b}]110\u{07}")
        XCTAssertEqual(terminal.caretColor, TerminalPalette.dark.caret)
    }

    /// The whole chain in one sequence, as xterm reads it.
    func testTheChainReachesTheCursor() {
        var chosen = HostColourChoices()
        chosen.take("10;#111;#222;#333")
        XCTAssertEqual([chosen.foreground, chosen.background, chosen.cursor], ["#111", "#222", "#333"])
        XCTAssertTrue(String(decoding: chosen.replay, as: UTF8.self).hasSuffix("\u{1b}]12;#333\u{07}"))
        chosen.take("112")
        XCTAssertNil(chosen.cursor)
    }

    // MARK: - Colours 16-255

    /// xterm's cube and grey ramp, which is Android's too, on either theme.
    /// SwiftTerm 1.20's default interpolated them from the theme instead.
    func testTheExtendedColoursAreXtermsOnEitherTheme() {
        host("\u{1b}[48;5;196m  \u{1b}[48;5;244m  \u{1b}[48;5;67m  \u{1b}[0m")
        for theme in [TerminalPalette.dark, .light] {
            colours.use(theme)
            XCTAssertEqual(pixel(x: 2, y: 4), [0xff, 0x00, 0x00], "196")
            assertClose(pixel(x: cell.width * 2 + 2, y: 4), [128, 128, 128], "244")
            assertClose(pixel(x: cell.width * 4 + 2, y: 4), [0x5f, 0x87, 0xaf], "67")
        }
    }

    /// A host that sets a palette entry and then the background, in one
    /// session, ends with both — SwiftTerm's default rebuilt the palette on
    /// every change of background.
    func testABackgroundSetAfterAPaletteEntryKeepsTheEntry() {
        host("\u{1b}]4;1;#00ff00\u{07}\u{1b}]11;#204060\u{07}\u{1b}[41m  \u{1b}[0m")
        XCTAssertEqual(pixel(x: 2, y: 4), [0x00, 0xff, 0x00])
        XCTAssertEqual(pixel(x: 300, y: 220), hostBlue)
    }

    // MARK: - The method

    /// Controls: what the theme alone draws, and palette entry 1 untouched.
    func testTheMethodReadsTheThemeAndThePalette() {
        XCTAssertEqual(pixel(x: 300, y: 220), rgb(UIColor.toTerminal(TerminalPalette.dark.background)))
        host("\u{1b}[41m      \u{1b}[0m")
        XCTAssertEqual(pixel(x: 4, y: 4), rgb(TerminalPalette.dark.ansi[1]))
        colours.use(.light)
        XCTAssertEqual(pixel(x: 300, y: 220), rgb(UIColor.toTerminal(TerminalPalette.light.background)))
        // The last pixel row, below the last whole row of cells.
        XCTAssertEqual(pixel(x: 300, y: 239), rgb(UIColor.toTerminal(TerminalPalette.light.background)))
        host("\u{1b}]11;#204060\u{07}")
        XCTAssertEqual(pixel(x: 300, y: 239), hostBlue, "the strip below the cells kept the theme's colour")
    }

    // MARK: - Helpers

    /// Within three of each channel. Drawing goes through colour management,
    /// which moves a mid-range channel by a step or two (244 reads 127/129/129);
    /// the ends — 0, 255, and the VGA values the controls use — come through
    /// exact, and so do the asserts that use them.
    private func assertClose(_ actual: [Int], _ expected: [Int], _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let close = actual.count == 3 && zip(actual, expected).allSatisfy { abs($0 - $1) <= 3 }
        XCTAssertTrue(close, "\(actual) is not \(expected): \(message)", file: file, line: line)
    }

    /// What the session's sink does with a chunk.
    private func host(_ text: String) {
        let bytes = Data(text.utf8)
        colours.hostSent(bytes)
        terminal.feed(byteArray: ArraySlice(bytes))
        colours.hostBytesApplied()
    }

    private var cell: (width: Int, height: Int) {
        let size = terminal.getTerminal()
        return (Int(terminal.bounds.width) / size.cols, Int(terminal.bounds.height) / size.rows)
    }

    private func components(_ color: UIColor) -> [Int] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())]
    }

    private func rgb(_ color: SwiftTerm.Color) -> [Int] {
        [Int(color.red >> 8), Int(color.green >> 8), Int(color.blue >> 8)]
    }

    /// One pixel of the terminal as drawn, at scale 1: the layer's background
    /// and then what `draw(_:)` put on top of it, which is how SwiftTerm paints
    /// on iOS — CoreGraphics, not Metal, unless asked.
    private func pixel(x: Int, y: Int) -> [Int] {
        window.layoutIfNeeded()
        terminal.setNeedsDisplay()
        terminal.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: terminal.bounds, format: format).image { context in
            terminal.layer.render(in: context.cgContext)
        }
        guard let cg = image.cgImage,
              let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return [] }
        let offset = y * cg.bytesPerRow + x * (cg.bitsPerPixel / 8)
        let little = cg.bitmapInfo.contains(.byteOrder32Little)
        let r = Int(bytes[offset + (little ? 2 : 0)])
        let g = Int(bytes[offset + 1])
        let b = Int(bytes[offset + (little ? 0 : 2)])
        return [r, g, b]
    }
}

private extension UIColor {
    static func toTerminal(_ color: UIColor) -> SwiftTerm.Color {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SwiftTerm.Color(red: UInt16(r * 65535), green: UInt16(g * 65535), blue: UInt16(b * 65535))
    }
}

/// The two pure halves: what a choice is, and where the sequences are.
final class HostColourChoicesTests: XCTestCase {

    func testAPaletteSchemeInOneSequenceIsTakenPairByPair() {
        var chosen = HostColourChoices()
        chosen.take("4;1;#ff0000;2;rgb:00/ff/00;300;#fff;3;?;x;#000")
        XCTAssertEqual(chosen.palette, [1: "#ff0000", 2: "rgb:00/ff/00"])
    }

    func testTheDefaultsChainAndAQuestionSetsNothing() {
        var chosen = HostColourChoices()
        chosen.take("10;#111;#222222")
        XCTAssertEqual(chosen.foreground, "#111")
        XCTAssertEqual(chosen.background, "#222222")
        chosen.take("11;?")
        XCTAssertEqual(chosen.background, "#222222")
        chosen.take("110")
        chosen.take("111")
        XCTAssertTrue(chosen.isEmpty)
    }

    func testOneHundredAndFourTakesBackOneEntryOrAll() {
        var chosen = HostColourChoices()
        chosen.take("4;1;#f00;2;#0f0;3;#00f")
        chosen.take("104;2")
        XCTAssertEqual(chosen.palette, [1: "#f00", 3: "#00f"])
        chosen.take("104")
        XCTAssertEqual(chosen.palette, [:])
    }

    /// X11's forms, and nothing else: a name would need the whole table, and
    /// noting a spec SwiftTerm refused would put back a colour it never took.
    func testOnlyTheSpecFormsThatSetAColourAreKept() {
        for good in ["#f00", "#ff0000", "#fff000fff", "#ffff0000ffff", "rgb:f/0/0", "RGB:ffff/0000/ffff", " #abc "] {
            XCTAssertNotNil(HostColourChoices.colourSpec(good), good)
        }
        for bad in ["", "?", "#", "#ff", "#fffff", "#fffffffffffffff", "rgb:1/2", "rgb:12345/0/0", "rgb:g/0/0", "red", "#ggg"] {
            XCTAssertNil(HostColourChoices.colourSpec(bad), bad)
        }
    }

    func testTheReplayIsTheSequencesThemselves() {
        var chosen = HostColourChoices()
        chosen.take("4;12;#0f0;1;#f00")
        chosen.take("11;rgb:20/40/60")
        XCTAssertEqual(
            String(decoding: chosen.replay, as: UTF8.self),
            "\u{1b}]4;1;#f00\u{07}\u{1b}]4;12;#0f0\u{07}\u{1b}]11;rgb:20/40/60\u{07}"
        )
    }

    func testTheWatcherFindsStringsSplitAcrossChunksAndBothTerminators() {
        var watcher = OSCWatcher()
        var found: [String] = []
        for chunk in ["text\u{1b}]4;1;#f", "00\u{07}more\u{1b}", "]11;#204060\u{1b}", "\\after"] {
            watcher.scan(Data(chunk.utf8)) { found.append($0) }
        }
        XCTAssertEqual(found, ["4;1;#f00", "11;#204060"])
        XCTAssertTrue(watcher.isAtGround)
    }

    func testTheWatcherKnowsWhenTheStreamIsInsideASequence() {
        var watcher = OSCWatcher()
        let cases: [(String, Bool)] = [
            ("plain", true), ("\u{1b}", false), ("[3", false), ("1m", true),
            ("\u{1b}]0;tit", false), ("le\u{07}", true),
            ("\u{1b}P1;2", false), ("\u{1b}\\", true),
            ("\u{1b}(", false), ("B", true),
            ("\u{1b}[12", false), ("\u{18}", true),
        ]
        for (chunk, atGround) in cases {
            watcher.scan(Data(chunk.utf8)) { _ in }
            XCTAssertEqual(watcher.isAtGround, atGround, chunk.debugDescription)
        }
    }

    func testAnAbandonedOrOverlongStringIsNotTaken() {
        var watcher = OSCWatcher()
        var found: [String] = []
        watcher.scan(Data("\u{1b}]11;#204060\u{18}".utf8)) { found.append($0) }
        let long = "\u{1b}]4;" + String(repeating: "1;#fff;", count: OSCWatcher.limit / 7 + 10) + "\u{07}"
        watcher.scan(Data(long.utf8)) { found.append($0) }
        watcher.scan(Data("\u{1b}]4;1;#0f0\u{07}".utf8)) { found.append($0) }
        XCTAssertEqual(found, ["4;1;#0f0"])
    }
}
