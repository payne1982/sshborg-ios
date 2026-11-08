// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import SSHBorg

/// The "last connected" part of a host row: Android's `LastSeenTest`, case for
/// case, and then the words, which on Android are the platform's business and
/// here go through the plural variations the string importer writes.
///
/// Every case fixes both ends of the clock, because a test that asks the system
/// what time it is passes at a different minute of the day.
final class LastSeenTests: XCTestCase {

    private let rome = TimeZone(identifier: "Europe/Rome")!

    private func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar(rome).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func seen(_ then: Date, _ now: Date, in zone: TimeZone? = nil) -> LastSeen {
        LastSeen.of(then, now: now, calendar: calendar(zone ?? rome))
    }

    // MARK: - The arithmetic

    func testAFewSecondsIsJustNow() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(now.addingTimeInterval(-59), now), .justNow)
    }

    func testTheMinuteBoundaryIsAMinuteNotNothing() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(now.addingTimeInterval(-60), now), .minutes(1))
        XCTAssertEqual(seen(now.addingTimeInterval(-59 * 60), now), .minutes(59))
    }

    func testAnHourIsHoursUpToTheDay() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(now.addingTimeInterval(-3600), now), .hours(1))
        XCTAssertEqual(seen(now.addingTimeInterval(-23 * 3600), now), .hours(23))
    }

    /// Half past midnight, three and a half hours after the connection.
    /// "Yesterday" would be true of the date and useless as an answer.
    func testLateLastNightIsStillSaidInHours() {
        XCTAssertEqual(seen(at(2026, 11, 3, 21), at(2026, 11, 4, 0, 30)), .hours(3))
    }

    func testADayAndABitIsYesterday() {
        XCTAssertEqual(seen(at(2026, 11, 3, 0), at(2026, 11, 4, 0, 30)), .yesterday)
    }

    func testTwoToSixCalendarDaysAreCounted() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(at(2026, 11, 2, 12), now), .days(2))
        XCTAssertEqual(seen(at(2026, 10, 29, 12), now), .days(6))
    }

    func testAWeekBackIsADateNotACount() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(at(2026, 10, 28, 12), now), .earlier)
        XCTAssertEqual(seen(at(2025, 1, 1, 12), now), .earlier)
    }

    /// A backup restored from a device whose clock was ahead.
    func testATimestampInTheFutureIsJustNowNeverANegativeCount() {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(seen(now.addingTimeInterval(3600), now), .justNow)
        XCTAssertEqual(seen(at(2027, 1, 1, 0), now), .justNow)
    }

    /// What a host whose `lastConnected` was written as 0 by some older import
    /// would look like.
    func testTheEpochIsADate() {
        XCTAssertEqual(seen(Date(timeIntervalSince1970: 0), at(2026, 11, 4, 12)), .earlier)
    }

    /// 26 hours apart, both ends near midnight: in Rome that crosses two dates,
    /// two hours further west it crosses one. The answer belongs to the calendar
    /// the person is reading, which is why the zone is a parameter.
    func testTheSameTwoInstantsAreADifferentNumberOfDaysInAnotherZone() {
        let then = at(2026, 11, 2, 23)
        let now = at(2026, 11, 4, 1)
        XCTAssertEqual(seen(then, now), .days(2))
        XCTAssertEqual(seen(then, now, in: TimeZone(identifier: "Atlantic/Azores")!), .yesterday)
    }

    // MARK: - The words

    private func bundle(_ language: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "no \(language).lproj in the app")
        return try XCTUnwrap(Bundle(path: path))
    }

    private func phrase(_ then: Date, _ now: Date, _ language: String) throws -> String {
        LastSeen.phrase(
            for: then, now: now, calendar: calendar(rome),
            bundle: try bundle(language), locale: Locale(identifier: language)
        )
    }

    /// The plural variation is chosen by the number, and a format with no number
    /// in it ("1 minute ago") is still the one picked for one.
    func testEnglishPicksOneAndOther() throws {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(try phrase(now.addingTimeInterval(-60), now, "en"), "1 minute ago")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-5 * 60), now, "en"), "5 minutes ago")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-3600), now, "en"), "1 hour ago")
        XCTAssertEqual(try phrase(at(2026, 11, 1, 12), now, "en"), "3 days ago")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-10), now, "en"), "just now")
        XCTAssertEqual(try phrase(at(2026, 11, 3, 8), now, "en"), "yesterday")
    }

    func testItalian() throws {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(try phrase(now.addingTimeInterval(-3600), now, "it"), "1 ora fa")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-2 * 3600), now, "it"), "2 ore fa")
        XCTAssertEqual(try phrase(at(2026, 11, 3, 8), now, "it"), "ieri")
    }

    /// Three forms, chosen by the last digits rather than by "is it one": 21 is
    /// singular, 3 is "few", 5 and 11 are "many". This is the case a hand-rolled
    /// `count == 1` would get wrong.
    func testRussianUsesItsThreeForms() throws {
        let now = at(2026, 11, 4, 12)
        XCTAssertEqual(try phrase(now.addingTimeInterval(-21 * 60), now, "ru"), "21 минуту назад")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-3 * 60), now, "ru"), "3 минуты назад")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-5 * 60), now, "ru"), "5 минут назад")
        XCTAssertEqual(try phrase(now.addingTimeInterval(-11 * 60), now, "ru"), "11 минут назад")
    }

    /// Past six days it is a date, in the language asked for.
    func testAnOldConnectionIsADateInTheLanguage() throws {
        let now = at(2026, 11, 4, 12)
        let said = try phrase(at(2026, 9, 14, 12), now, "it")
        XCTAssertTrue(said.contains("14"), said)
        XCTAssertTrue(said.lowercased().contains("set"), said)
    }
}
