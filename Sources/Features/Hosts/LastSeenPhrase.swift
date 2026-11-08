// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

extension LastSeen {

    /// How long ago `date` was, in words: a count up to six days, and the date
    /// itself beyond that.
    ///
    /// Read off the clock when the row is drawn, and it does not tick, as on
    /// Android: the list is drawn again when a connection updates the host and
    /// whenever it comes back on screen, which covers everything a minute of
    /// staring at the list could change.
    ///
    /// `bundle` and `locale` are there for the tests, which ask for languages the
    /// simulator is not set to.
    static func phrase(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        switch of(date, now: now, calendar: calendar) {
        case .justNow:
            return bundle.localizedString(forKey: "host_last_just_now", value: nil, table: nil)
        case .yesterday:
            return bundle.localizedString(forKey: "host_last_yesterday", value: nil, table: nil)
        case .minutes(let count):
            return Plural.string("host_last_minutes", count: count, bundle: bundle, locale: locale)
        case .hours(let count):
            return Plural.string("host_last_hours", count: count, bundle: bundle, locale: locale)
        case .days(let count):
            return Plural.string("host_last_days", count: count, bundle: bundle, locale: locale)
        case .earlier:
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            style.locale = locale
            style.timeZone = calendar.timeZone
            return date.formatted(style)
        }
    }
}
