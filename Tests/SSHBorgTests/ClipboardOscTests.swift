// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftTerm
import UIKit
import XCTest

@testable import SSHBorg

/// `OSC 52`: a host may put text on the clipboard when it has been allowed to,
/// and may never read it. Android's `8586af9` and its `ClipboardOscTest`.
///
/// Up to 1.4.0 this app answered both forms for every host without a word:
/// `ESC ] 52 ; c ; ?` typed the phone's clipboard back into the session.
@MainActor
final class ClipboardOscTests: XCTestCase {

    private var database: AppDatabase!
    private var hosts: HostRepository!
    private var keys: SSHKeyRepository!

    /// What the pasteboard holds before each test, so that "nothing changed"
    /// can be asserted against something this test put there itself.
    private let sentinel = "sentinel-\(UUID().uuidString)"

    override func setUpWithError() throws {
        database = try AppDatabase.makeInMemory()
        hosts = HostRepository(database)
        keys = SSHKeyRepository(database)
        UIPasteboard.general.string = sentinel
    }

    // MARK: - The read

    /// The threat is real: SwiftTerm does type the answer back into the
    /// session whenever its delegate gives one. Without this the next test
    /// could pass because the query never reached the delegate at all.
    func testSwiftTermAnswersAQueryWhenItsDelegateGivesSomething() {
        let recorder = RecordingDelegate(answer: { Data("hunter2".utf8) })
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.terminalDelegate = recorder

        view.feed(text: "\u{1B}]52;c;?\u{07}")

        let sent = String(decoding: recorder.sent, as: UTF8.self)
        XCTAssertTrue(
            sent.contains("52;c;" + Data("hunter2".utf8).base64EncodedString()),
            "SwiftTerm no longer answers OSC 52 queries, so the next test proves nothing: \(sent.debugDescription)"
        )
    }

    /// And the app's delegate gives it nothing, whatever the clipboard holds
    /// and whatever the host is allowed.
    func testTheAppNeverAnswersAClipboardQuery() {
        let bridge = TerminalDelegateBridge()
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let recorder = RecordingDelegate(answer: { bridge.clipboardRead(source: view) })
        view.terminalDelegate = recorder

        for query in ["\u{1B}]52;c;?\u{07}", "\u{1B}]52;;?\u{1B}\\", "\u{1B}]52;p;?\u{07}"] {
            view.feed(text: query)
        }

        XCTAssertTrue(recorder.sent.isEmpty, "the clipboard went back to the host: \(recorder.sent)")
        XCTAssertNil(bridge.clipboardRead(source: view))
    }

    // MARK: - The write

    func testAnAllowedHostOnScreenWritesTheClipboardAndSaysSo() async throws {
        let session = try await makeSession(clipboardWrite: true, inFront: true)

        session.terminalView.feed(text: osc52("from the server"))

        try await waitUntil { UIPasteboard.general.string == "from the server" }
        XCTAssertNotNil(session.clipboardNotice, "the clipboard changed without a word")
    }

    /// tmux sends an empty selection; insisting on `c` would fail the commonest
    /// case there is.
    func testAnySelectionIsTheClipboard() async throws {
        let session = try await makeSession(clipboardWrite: true, inFront: true)

        session.terminalView.feed(text: osc52("from tmux", selection: ""))

        try await waitUntil { UIPasteboard.general.string == "from tmux" }
    }

    func testAHostThatWasNotAllowedCannotWrite() async throws {
        let session = try await makeSession(clipboardWrite: false, inFront: true)

        session.terminalView.feed(text: osc52("not allowed"))

        try await settle()
        XCTAssertEqual(UIPasteboard.general.string, sentinel)
        XCTAssertNil(session.clipboardNotice)
    }

    /// A session in the background keeps parsing; what it asks for while
    /// nobody is looking is dropped, not kept for later.
    func testNobodyLookingMeansNothingIsWrittenNorKept() async throws {
        var looking = false
        let session = try await makeSession(clipboardWrite: true, inFront: false)
        session.isInFrontOfSomebody = { looking }

        session.terminalView.feed(text: osc52("while away"))
        try await settle()
        looking = true
        try await settle()

        XCTAssertEqual(UIPasteboard.general.string, sentinel)
        XCTAssertNil(session.clipboardNotice)
    }

    /// The switch is read at the moment of the request, so turning it off in
    /// the editor holds for a tab that is already open.
    func testTheSwitchIsReadWhenTheRequestArrives() async throws {
        let session = try await makeSession(clipboardWrite: true, inFront: true)
        try await hosts.updateClipboardWrite(id: try XCTUnwrap(session.host.id), to: false)

        session.terminalView.feed(text: osc52("after it was turned off"))

        try await settle()
        XCTAssertEqual(UIPasteboard.general.string, sentinel)
    }

    func testDisableWritesTheHostOffForGood() async throws {
        let session = try await makeSession(clipboardWrite: true, inFront: true)
        session.terminalView.feed(text: osc52("once"))
        try await waitUntil { session.clipboardNotice != nil }

        session.refuseClipboardFromHost()

        XCTAssertNil(session.clipboardNotice)
        let id = try XCTUnwrap(session.host.id)
        try await waitUntil { (try? await self.hosts.fetch(id: id))?.clipboardWrite == false }

        UIPasteboard.general.string = sentinel
        session.terminalView.feed(text: osc52("twice"))
        try await settle()
        XCTAssertEqual(UIPasteboard.general.string, sentinel)
    }

    /// What a hostile payload costs: nothing. This runs where host bytes are
    /// applied, and an exception there would end the session.
    func testAPayloadThatIsNotBase64IsIgnored() async throws {
        let session = try await makeSession(clipboardWrite: true, inFront: true)

        session.terminalView.feed(text: "\u{1B}]52;c;!!!not base64!!!\u{07}")
        session.terminalView.feed(text: "\u{1B}]52;c;\u{07}")
        session.terminalView.feed(text: "\u{1B}]52\u{07}")

        try await settle()
        XCTAssertEqual(UIPasteboard.general.string, sentinel)
        XCTAssertNil(session.clipboardNotice)
    }

    // MARK: - The setting itself

    func testANewHostAndAnOldBackupDoNotHaveTheClipboard() throws {
        XCTAssertFalse(Host(label: "a", hostname: "a.example", username: "u").clipboardWrite)

        let old = #"{"version":10,"hosts":[{"label":"a","hostname":"a.example","username":"u"}]}"#
        XCTAssertFalse(try BackupArchive.decode(Data(old.utf8)).hosts[0].clipboardWrite)

        // Anything but a real `true` is a silence.
        let odd = #"{"version":11,"hosts":[{"label":"a","hostname":"a.example","username":"u","clipboardWrite":"yes"}]}"#
        XCTAssertFalse(try BackupArchive.decode(Data(odd.utf8)).hosts[0].clipboardWrite)
    }

    func testTheBackupCarriesTheSwitchOnlyWhenItIsOn() throws {
        var on = BackupArchive.HostEntry(label: "on", hostname: "a.example", username: "u")
        on.clipboardWrite = true
        let off = BackupArchive.HostEntry(label: "off", hostname: "b.example", username: "u")
        let archive = BackupArchive(exportedAt: "2026-11-30T10:00:00.000Z", hosts: [on, off])

        let data = try archive.jsonData()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "clipboardWrite").count - 1, 1, text)
        XCTAssertEqual(try BackupArchive.decode(data).hosts.map(\.clipboardWrite), [true, false])
        XCTAssertEqual(BackupArchive.currentVersion, 11)
    }

    // MARK: - Helpers

    private func makeSession(clipboardWrite: Bool, inFront: Bool) async throws -> TerminalSession {
        var host = Host(label: "osc52", hostname: "osc52.example", username: "u")
        host.clipboardWrite = clipboardWrite
        let session = TerminalSession(host: try await hosts.save(host), hosts: hosts, keys: keys)
        session.isInFrontOfSomebody = { inFront }
        return session
    }

    private func osc52(_ text: String, selection: String = "c") -> String {
        "\u{1B}]52;\(selection);\(Data(text.utf8).base64EncodedString())\u{07}"
    }

    /// Long enough for the row to be read and a write that was going to land
    /// to have landed.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    private func waitUntil(
        _ condition: @escaping () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out", file: file, line: line)
    }
}

/// A SwiftTerm delegate that remembers what the terminal sent back to the host,
/// and answers clipboard queries with whatever it is given.
private final class RecordingDelegate: TerminalViewDelegate {

    private let answer: () -> Data?
    private(set) var sent = Data()

    init(answer: @escaping () -> Data?) {
        self.answer = answer
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(contentsOf: data) }
    func clipboardRead(source: TerminalView) -> Data? { answer() }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
