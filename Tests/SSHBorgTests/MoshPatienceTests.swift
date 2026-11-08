// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SSHBorg

/// The two timers behind a mosh session's patience, and the one invariant that
/// matters: the client gives up before the server does, whatever the setting
/// says. Android's `MoshPatienceTest`, case for case.
final class MoshPatienceTests: XCTestCase {

    func testTheDefaultIsAnHourAndTheClientGetsFiveMinutesLess() {
        XCTAssertEqual(MoshPatience.serverMinutes(MoshPatience.defaultMinutes), 60)
        XCTAssertEqual(MoshPatience.serverSeconds(MoshPatience.defaultMinutes), 3_600)
        XCTAssertEqual(MoshPatience.clientMilliseconds(MoshPatience.defaultMinutes), 55 * 60 * 1000)
        XCTAssertEqual(MoshBootstrap.defaultNetworkTimeout, 3_600)
        XCTAssertEqual(MoshTerminalTransport.silenceLimit, 55 * 60 * 1000)
    }

    func testAnHourIsTheFloorNotJustTheDefault() {
        for asked in [Int.min, -1, 0, 1, 30, 59] {
            XCTAssertEqual(MoshPatience.serverMinutes(asked), MoshPatience.defaultMinutes, "\(asked)")
        }
    }

    func testADayIsTheCeiling() {
        XCTAssertEqual(MoshPatience.serverMinutes(Int.max), MoshPatience.maximumMinutes)
        XCTAssertEqual(MoshPatience.serverMinutes(48 * 60), MoshPatience.maximumMinutes)
    }

    func testTheClientAlwaysGivesUpFirst() {
        for stored in MoshPatience.choices + [Int.min, -7, 0, 61, 90, 1439, Int.max] {
            let server = MoshTime(MoshPatience.serverSeconds(stored)) * 1000
            let client = MoshPatience.clientMilliseconds(stored)
            XCTAssertLessThan(client, server, "stored \(stored)")
            XCTAssertGreaterThanOrEqual(client, 55 * 60 * 1000, "too short to be worth having")
            XCTAssertEqual(server - client, MoshTime(MoshPatience.clientMarginMinutes) * 60 * 1000)
        }
    }

    func testEveryChoiceOfferedIsOneTheLimitsAllow() {
        for minutes in MoshPatience.choices {
            XCTAssertEqual(MoshPatience.serverMinutes(minutes), minutes)
            XCTAssertEqual(minutes % 60, 0, "whole hours, so the label can say hours")
        }
        XCTAssertEqual(MoshPatience.choices.first, MoshPatience.defaultMinutes)
        XCTAssertEqual(MoshPatience.choices.last, MoshPatience.maximumMinutes)
    }

    /// The figure reaches the server's command line.
    func testTheServerIsToldTheSetting() {
        let line = MoshBootstrap.command(networkTimeout: MoshPatience.serverSeconds(480))
        XCTAssertTrue(line.hasPrefix("env MOSH_SERVER_NETWORK_TMOUT=28800 "), line)
    }
}
