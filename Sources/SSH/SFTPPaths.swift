// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Remote paths, as arithmetic on strings. Android's `SftpPaths` (`493a2f2`).
///
/// The browser normally only appends a name to the folder it is in, so it never
/// had to work out what a path means. A path typed by hand does, and what is
/// typed is a shell habit — `..`, a bare name, `~` — not a path. Resolving it
/// here, away from the channel, is what lets it be tested without a server.
///
/// Nothing in here asks the server anything: the answer is only where to go
/// and ask.
enum SFTPPaths {

    /// What `input`, typed by hand, means for somebody standing in `cwd` on a
    /// connection that opened in `home` — or `nil` when it means nothing.
    ///
    /// A leading `~` is the home folder, anything not starting with `/` hangs
    /// off `cwd`, and `.`, `..` and repeated slashes are resolved here rather
    /// than left to the server, which is free to answer about `/a/../b` without
    /// saying it was `/b`. `..` at the root stays at the root, as `cd` does.
    ///
    /// The outer whitespace goes: a name may end in a space, but a path from a
    /// soft keyboard ends in one far more often, and that is the case worth
    /// being right about. A NUL cannot be in a path at all.
    static func resolve(_ input: String, cwd: String, home: String) -> String? {
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, !typed.contains("\u{0}") else { return nil }

        let base = String(home.reversed().drop { $0 == "/" }.reversed())
        let expanded: String
        if typed == "~" {
            expanded = base + "/"
        } else if typed.hasPrefix("~/") {
            expanded = base + "/" + typed.dropFirst(2)
        } else if typed.hasPrefix("/") {
            expanded = typed
        } else {
            expanded = String(cwd.reversed().drop { $0 == "/" }.reversed()) + "/" + typed
        }

        var names: [Substring] = []
        for part in expanded.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !names.isEmpty { names.removeLast() }
            default: names.append(part)
            }
        }
        return "/" + names.joined(separator: "/")
    }
}
