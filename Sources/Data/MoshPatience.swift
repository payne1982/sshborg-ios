// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How long a mosh session outlives the network it was born on. Android's
/// `MoshPatience`, numbers and all (`c3070dc`).
///
/// There are two clocks and they belong to different machines, which is why
/// this is one setting and not two:
///
/// - the **server** is told `MOSH_SERVER_NETWORK_TMOUT`, and that is the real
///   figure: it keeps the shell, and everything running in it, alive on
///   somebody's host after the phone has stopped answering. Raising it is the
///   part with a cost, which is why it is the part the person chooses;
/// - the **client** gives up on its own a few minutes earlier. It has to be
///   earlier: waiting longer than the server means saying "still trying" about a
///   shell that has already exited, and then reconnecting somebody to nothing.
///   ``clientMarginMinutes`` is the gap.
///
/// The floor is an hour because that was the figure before the setting existed,
/// and because anything shorter is what mosh is there to prevent.
///
/// It matters more here than on Android: iOS suspends the app within seconds of
/// it leaving the screen, and a suspended app sends nothing at all, so the
/// server's figure is the whole of how long a phone can stay in a pocket and
/// still come back to its session.
enum MoshPatience {

    /// Both the default and the shortest allowed: see the type's note.
    static let defaultMinutes = 60

    /// A day. Past this the question is no longer "did I lose the network".
    static let maximumMinutes = 24 * 60

    /// How far ahead of the server the client gives up.
    static let clientMarginMinutes = 5

    /// The choices offered in Settings, in minutes.
    static let choices = [60, 120, 240, 480, 720, 1440]

    /// What the server is told, whatever a stored or hand-edited value says.
    static func serverMinutes(_ stored: Int) -> Int {
        min(max(stored, defaultMinutes), maximumMinutes)
    }

    /// The same, in the seconds `MOSH_SERVER_NETWORK_TMOUT` wants.
    static func serverSeconds(_ stored: Int) -> Int {
        serverMinutes(stored) * 60
    }

    /// How long the client keeps trying, in milliseconds: the server's figure
    /// less ``clientMarginMinutes``. Derived here, in one place, so that moving
    /// either number can only move both together.
    static func clientMilliseconds(_ stored: Int) -> MoshTime {
        MoshTime(serverMinutes(stored) - clientMarginMinutes) * 60 * 1000
    }
}
