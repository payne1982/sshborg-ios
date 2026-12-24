// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The one `ssh` line typed into a bastion's own terminal to reach the host
/// behind it.
///
/// It exists because mosh cannot be tunnelled. A jump hop is an SSH channel
/// inside the hop's own connection, and mosh has no channels at all: it carries
/// one terminal's screen state over UDP and nothing else. So when a host's
/// first hop is itself a mosh host, the session is made *to the bastion* over
/// mosh and the rest of the way is walked by the bastion's own ssh client.
///
/// That is not a consolation prize. The terminal then lives on a machine whose
/// network does not change, which is the arrangement mosh's own documentation
/// recommends over any attempt to jump: the phone's walk from Wi-Fi to a
/// carrier touches only the hop mosh protects, and the inward `ssh` is server
/// to server and never notices. On iOS it is worth more still, because the hop
/// it protects is also the one the system suspends.
///
/// The rest of the chain is handed over as `-J` rather than typed one hop at a
/// time. `ssh h1; ssh h2` does not nest — the `;` runs the second one back on
/// the bastion once the first has exited — and writing the lines ahead of one
/// another is a race against every prompt the hops raise, where a host-key
/// question or a password prompt eats the line that was already in flight. One
/// command, walked by a client that knows how to wait for its own prompts.
///
/// It ends with `; exit`, so that logging out of the target ends the session
/// instead of leaving the person on a bastion they never asked to be on: the
/// shell goes, `mosh-server` goes with it, and the tab closes the way it does
/// for any other host. The `;` is the same property that makes it the wrong
/// separator for chaining hops — it runs back on the bastion once ssh has
/// exited — which here is exactly the moment the shell has nothing left to do.
///
/// A bare `exit`, and not `[ $? = 255 ] || exit` to keep ssh's own failures on
/// screen. The line is typed into whatever login shell the bastion happens to
/// run, and `$?` is not that shell's exit status everywhere: tcsh spells it
/// `$status`, and fish has a parse error written specially for `$?`, which
/// would mean the whole line is refused and **not even the ssh runs**. `exit`
/// is the one word sh, bash, zsh, ash, fish and tcsh all read the same way.
/// What it costs is ssh's error message, which the shell exiting behind it
/// carries off the screen — and ``failedRatherThanLoggedOut(typedAt:endedAt:)``
/// is how the session gets it back.
///
/// Translated from Android's `BastionHop` (`0ed9722`, and `62f01a3`/`4f6a55f`
/// for the exit and the clock).
enum BastionHop {

    /// A machine on the composed command line.
    struct Endpoint: Equatable {
        let user: String
        let host: String
        let port: Int

        init(user: String, host: String, port: Int = BastionHop.defaultPort) {
            self.user = user
            self.host = host
            self.port = port
        }
    }

    /// The port that needs no `-p` and no `:suffix`.
    static let defaultPort = 22

    /// The command, or `nil` when a name on it would not survive the shell it is
    /// typed into.
    ///
    /// - Parameters:
    ///   - target: the host actually being reached — the row the person tapped.
    ///   - through: the hops after the bastion, in order; empty when the bastion
    ///     is the only one.
    static func compose(target: Endpoint, through: [Endpoint] = []) -> String? {
        guard isSafe(target), through.allSatisfy(isSafe) else { return nil }

        var line = "ssh"
        if !through.isEmpty {
            let chain = through.map { hop in
                let port = hop.port == defaultPort ? "" : ":\(hop.port)"
                return "\(hop.user)@\(bracketed(hop.host))\(port)"
            }
            line += " -J " + chain.joined(separator: ",")
        }
        if target.port != defaultPort { line += " -p \(target.port)" }
        line += " \(target.user)@\(target.host)"
        line += "; exit"
        return line
    }

    /// How soon after the line is typed a clean end means the ssh failed rather
    /// than somebody having logged out.
    ///
    /// Two seconds, and deliberately **mean**. Without ssh's exit status this
    /// window is a guess, and the two ways of being wrong do not cost the same:
    /// a failure reported as a logout costs a reconnection to see the reason
    /// again, while a logout reported as a failure is the app telling somebody
    /// something false about what just happened in front of them. A guess may
    /// miss; it may not invent. (Android tried ten and came back to two, for
    /// that reason: ten holds a real session opened by mistake and left at
    /// once.)
    ///
    /// So what this catches is ssh's immediate refusals — a host key it will not
    /// accept, no route, a connection refused, a name that does not resolve —
    /// each printed before any prompt appears. Three wrong passwords and a
    /// connection that times out take longer and are not caught: both lose a
    /// message rather than invent one.
    static let failedWithin: TimeInterval = 2

    /// Whether a session that ended cleanly ended because this line failed.
    ///
    /// Asked of the clock because it cannot be asked of the shell: with `; exit`
    /// on the line, ssh's own failure takes the bastion's shell with it and
    /// arrives as an ordinary clean exit, indistinguishable from a logout. The
    /// interval between the line going out and the session ending is ours, and
    /// needs to know nothing about the shell on the other side.
    ///
    /// - Parameters:
    ///   - typedAt: when the line went out, on a monotonic clock, or `nil` when
    ///     no line was ever typed — every session that is not a jump walked from
    ///     a bastion, and they all answer `false`.
    ///   - endedAt: when the session ended, on the same clock.
    static func failedRatherThanLoggedOut(typedAt: TimeInterval?, endedAt: TimeInterval) -> Bool {
        guard let typedAt else { return false }
        return (0...failedWithin).contains(endedAt - typedAt)
    }

    /// An IPv6 literal inside `-J` needs its brackets: `user@2001:db8::1:2222`
    /// has no reading, and ssh's own answer to that is
    /// `user@[2001:db8::1]:2222`. The final target never takes a port suffix —
    /// it gets `-p` — so it is left exactly as it was typed.
    private static func bracketed(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    /// What may appear in a name that we put on somebody else's shell command
    /// line.
    ///
    /// The line is typed into an interactive shell on the bastion, so a name
    /// carrying a space, a quote or a `$` would stop being one argument.
    /// Everything a host name or a user name can legally hold is allowed here,
    /// brackets and `%` included for an IPv6 literal with a scope id; anything
    /// else means the line is not composed at all.
    ///
    /// Quoting every name would have worked too, and Android tried it first. It
    /// was dropped because this line is read by the person it is typed in front
    /// of — and edited by them, which is the other thing they do with it — and
    /// `ssh '…'@'…'` is not a line anyone wants to meet.
    private static func isSafe(_ endpoint: Endpoint) -> Bool {
        (1...65535).contains(endpoint.port)
            && isSafe(endpoint.user)
            && isSafe(endpoint.host)
    }

    private static func isSafe(_ name: String) -> Bool {
        // A name that begins with `-` is read by ssh as an option and not as a
        // name, which is a way onto the command line the character set does not
        // close by itself: `-oProxyCommand` is made only of characters a host
        // name may contain. Nothing legitimate starts with one.
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }

        return name.allSatisfy { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || ".-_:[]%".contains(character)
        }
    }
}
