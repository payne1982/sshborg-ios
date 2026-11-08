// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A catalogue string that varies by count: Android's `<plurals>`, imported by
/// `scripts/import-android-strings.py` as a plural variation.
///
/// The typed constants in `Strings.swift` are `LocalizedStringResource`s, and a
/// resource with no argument has nothing to choose a plural form by. The
/// variation is chosen when the localized format is *formatted* with a number,
/// so the format is fetched from the bundle and given the count here. The count
/// is then what the language's own rules look at: Russian and Ukrainian pick
/// among three forms, Japanese and Chinese have one.
///
/// Android's plural texts use `%d`; the count is passed as an `Int`, which is
/// what `%d` reads on every platform the app runs on.
enum Plural {

    static func string(
        _ key: String,
        count: Int,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        return String(format: format, locale: locale, count)
    }
}
