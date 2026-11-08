// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How long ago something happened, in the unit a person would say it in.
///
/// Android's `data/LastSeen.kt`, and split the same way: the arithmetic, which
/// has the traps, lives here where a test can fix both ends of the clock, and
/// the wording stays with the string catalogue, which already knows each
/// language's plural rules. Nothing in here knows a language.
enum LastSeen: Equatable {

    /// Under a minute: no number is worth printing.
    case justNow

    /// 1...59 minutes.
    case minutes(Int)

    /// 1...23 hours.
    case hours(Int)

    /// The calendar day before this one, however many hours back that is.
    case yesterday

    /// 2...6 calendar days.
    case days(Int)

    /// A week or more: the date is said instead, because "47 days ago" is a
    /// number nobody converts back.
    case earlier

    /// Which of those `then` is, seen from `now`.
    ///
    /// Two things are deliberate, both as on Android.
    ///
    /// **The day buckets count calendar days, not 24-hour blocks**, because
    /// "yesterday" is said of a date and not of an interval: at half past
    /// midnight, something from eleven last night is yesterday, and "1 day ago"
    /// would be wrong in both directions. Below a day the hours are used anyway,
    /// since "three hours ago" is more use at 01:00 than "yesterday", so the
    /// calendar only decides where it is the only honest answer. `calendar`
    /// carries the time zone the dates are read in.
    ///
    /// **A timestamp in the future is ``justNow``**, not a negative count. It
    /// happens for real: a backup restored from a device whose clock was ahead,
    /// or a clock corrected backwards between the connection and the list.
    static func of(_ then: Date, now: Date = Date(), calendar: Calendar = .current) -> LastSeen {
        let elapsed = now.timeIntervalSince(then)
        if elapsed < minute { return .justNow }
        if elapsed < hour { return .minutes(Int(elapsed / minute)) }
        if elapsed < day { return .hours(Int(elapsed / hour)) }

        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: then),
            to: calendar.startOfDay(for: now)
        ).day ?? Int.max
        switch days {
        case ...1: return .yesterday
        case ..<7: return .days(days)
        default: return .earlier
        }
    }

    private static let minute: TimeInterval = 60
    private static let hour: TimeInterval = 60 * minute
    private static let day: TimeInterval = 24 * hour
}
