// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The backup file, in the format the Android app reads and writes.
///
/// This is the one place where the two platforms have to agree byte for byte,
/// because the point of it is moving a configuration between them: export from
/// SSHBorg on Android, import here, and every host is there. So the shape is not
/// designed, it is *matched* — field names, defaults and omissions all follow
/// `SettingsViewModel.exportHosts` in the Android source, and the tests check
/// against a file that app produced rather than against our own writer.
///
/// **A backup carries no credentials.** No password, no key, no pinned host
/// key. That is deliberate on Android and kept here: the file is meant to be
/// moved between devices and mailed to oneself, and it can be handled as
/// ordinary configuration rather than as a secret.
///
/// Version 7 did add the last-connected time, which used to be left out with
/// the secrets. It is not one: it says when, not how, and without it a restore
/// silently resets the "recently used" order it feeds.
///
/// Encoding is by hand rather than `Codable` because the format omits null
/// fields entirely instead of writing `null`, and `Codable` would need almost as
/// much custom code to do that as writing it out plainly.
struct BackupArchive: Equatable {

    /// What each version added, following the Android writer: 2 `groups`, 3
    /// `settings`, 4 `keyLabel`, 5 `sftpShowHidden`, 6 the extra-key bars in
    /// `settings`, 7 the host list order — `position` on a group and on a host,
    /// plus `lastConnected` and `connectCount`, 8 the per-host `mosh` switch,
    /// 9 the three mosh settings, 10 `mosh_session_minutes` (Android's
    /// `c3070dc`) and the three settings it found it had never exported, 11 the
    /// per-host `clipboardWrite` (Android's `8586af9`). Older files still load — their missing
    /// sections simply do not apply, and neither reader branches on the number.
    ///
    /// ⚠️ The note below is out of date as of 29/10/2026: this app now reads all
    /// four. The reason they were carried before it did is still the reason the
    /// format is what it is, so it stays written down.
    ///
    /// The mosh fields are carried although this app does nothing with them,
    /// because the alternative is worse than not having the feature: a backup
    /// round-tripped through here would hand Android back every host with mosh
    /// off. The omission rules are Android's own and are followed exactly —
    /// `mosh` for every host even when off, since "a backup is what the hosts
    /// were, not a set of things to add", and the other three only when they
    /// say something.
    ///
    /// It sat at 3 while `keyLabel` was already being written, which is the
    /// failure mode of a version field nobody reads: nothing broke, and the
    /// number quietly stopped describing the file.
    static let currentVersion = 11

    var version: Int = currentVersion
    var exportedAt: String
    var groups: [Group] = []
    var hosts: [HostEntry] = []
    var settings: Settings?

    struct Group: Equatable {
        var name: String
        /// ARGB, matching ``HostGroup/swatches``.
        var color: Int
        /// Place in the manual list order, or `nil` when the group has none.
        var position: Int?
    }

    /// A host as the backup carries it: identity and behaviour, never secrets.
    struct HostEntry: Equatable {
        var label: String
        var hostname: String
        var port: Int = 22
        var username: String
        var agentForwarding: Bool = false
        var jumpMode: String = Host.JumpMode.simple.rawValue
        var sftpStartMode: String = Host.SFTPStartMode.last.rawValue
        var sftpShowHidden: Bool = false
        var allowLegacyCiphers: Bool = false

        var jumpHosts: String?

        /// Exported for fidelity with Android, and of no use across devices: it
        /// holds local row IDs, which mean nothing in another installation. A
        /// host imported in `host_list` mode therefore arrives with a jump list
        /// that has to be re-picked. Carrying the field anyway means a backup
        /// round-tripped through this app is byte-identical to the Android one.
        var jumpHostIdList: String?

        var portForwardings: String?
        var sftpStartDir: String?

        /// Group *name*, not ID: names are what survive between installations.
        var group: String?

        /// Label of the SSH key this host uses, if any.
        ///
        /// The label rather than the row ID, for the same reason groups travel
        /// by name: an ID means nothing in another installation. The key itself
        /// is never exported — only which one to look for — so a backup still
        /// carries no secret. A host whose key is not present after import is
        /// simply left without one.
        var keyLabel: String?

        /// Per-host ARGB tint, or `nil` to inherit the group's.
        var color: Int?

        /// Place in the manual list order, scoped to the host's section.
        var position: Int?

        /// Milliseconds since the Unix epoch, or `nil` for a host never
        /// connected to. Feeds the "recently used" order.
        var lastConnected: Int64?

        /// Feeds the "most used" order. Android omits the field when it is
        /// zero, so a host that has never been connected to carries neither
        /// this nor ``lastConnected``.
        var connectCount: Int = 0

        /// The per-host mosh switch, version 8. Written for every host even
        /// when off, unlike everything else that can be left out.
        var mosh: Bool = false

        /// The three mosh settings, version 9, written only when they say
        /// something: `auto`, no port range and no command are what a host left
        /// on the defaults has, and what a backup from 8 or earlier means.
        var moshFamily: String = "auto"
        var moshPorts: String?
        var moshCommand: String?

        /// Version 11: whether the host may write to the clipboard with OSC 52.
        /// Written only when on, and a silence reads as off — a restore must
        /// never grant a machine the clipboard.
        var clipboardWrite: Bool = false
    }

    /// The preference keys the Android app exports, by its own names.
    struct Settings: Equatable {
        var confirmExit: Bool?
        var lockTimeoutSeconds: Int?
        var invertTerminalScroll: Bool?
        var nightMode: Int?
        var allowScreenshots: Bool?
        var scrollbackLines: Int?
        var terminalFontSize: Int?
        var keepScreenOn: Bool?
        var terminalColorScheme: Int?
        var historySuggestions: Bool?
        var suggestionsBarSticky: Bool?
        var doubleTapAction: Int?
        var extraKeysBarPinned: Bool?
        /// Raw ``HostSort`` value: the order of the host list (#16).
        var hostSortMode: Int?
        /// Id of the extra-key bar in use, and the user's own bars. The bars
        /// travel whole, in the Android JSON shape, see ``ExtraBarJSON``.
        var extraBarSelected: String?
        var extraBarCustom: [ExtraBar]?
        /// Version 10: how long a mosh session outlives its network, in
        /// minutes. See ``MoshPatience``.
        var moshSessionMinutes: Int? = nil
        /// Three that Android had always stored and never exported, until
        /// `687bfb9`. `terminal_hide_status_bar` has no setting on iOS and is
        /// carried so that it goes back to Android as it came.
        var terminalBarAutoHide: Bool? = nil
        var terminalHideStatusBar: Bool? = nil
        var sftpSortDirsFirst: Bool? = nil
        /// Android's 1.24.0: whether a session starts with a tap as a click.
        var tapIsClick: Bool? = nil
    }

    enum DecodingFailure: LocalizedError, Equatable {
        case notJSON
        case missingHosts
        case malformedHost(index: Int)

        var errorDescription: String? {
            switch self {
            case .notJSON:
                return "That file is not a SSHBorg backup."
            case .missingHosts:
                return "The backup contains no host list."
            case .malformedHost(let index):
                return "Host number \(index + 1) in the backup is incomplete."
            }
        }
    }
}

// MARK: - Writing

extension BackupArchive {

    /// Android writes with `JSONObject.toString(2)`, so this uses the same
    /// two-space indentation. Nothing depends on it, but a file a user opens in
    /// an editor should look the same on both platforms.
    func jsonData() throws -> Data {
        var root: [String: Any] = [
            "version": version,
            "exported_at": exportedAt,
            "groups": groups.map(Self.encode),
            "hosts": hosts.map(Self.encode),
        ]
        if let settings {
            root["settings"] = Self.encode(settings)
        }

        return try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    private static func encode(_ group: Group) -> [String: Any] {
        var object: [String: Any] = ["name": group.name, "color": group.color]
        if let value = group.position { object["position"] = value }
        return object
    }

    private static func encode(_ host: HostEntry) -> [String: Any] {
        var object: [String: Any] = [
            "label": host.label,
            "hostname": host.hostname,
            "port": host.port,
            "username": host.username,
            "agentForwarding": host.agentForwarding,
            "jumpMode": host.jumpMode,
            "sftpStartMode": host.sftpStartMode,
            "sftpShowHidden": host.sftpShowHidden,
            "allowLegacyCiphers": host.allowLegacyCiphers,
        ]

        // Absent rather than null, which is what the Android writer does: it
        // only puts these when the value is non-null.
        if let value = host.jumpHosts { object["jumpHosts"] = value }
        if let value = host.jumpHostIdList { object["jumpHostIdList"] = value }
        if let value = host.portForwardings { object["portForwardings"] = value }
        if let value = host.sftpStartDir { object["sftpStartDir"] = value }
        if let value = host.group { object["group"] = value }
        if let value = host.keyLabel { object["keyLabel"] = value }
        if let value = host.color { object["color"] = value }

        // Host list order (#16). Without these a restore loses the manual
        // arrangement and both usage-based orders start again from nothing.
        if let value = host.position { object["position"] = value }
        if let value = host.lastConnected { object["lastConnected"] = value }
        if host.connectCount > 0 { object["connectCount"] = host.connectCount }

        // Version 8 and 9. `mosh` goes in whatever it is, the other three only
        // when they are not the default — the Android writer's own rule.
        object["mosh"] = host.mosh
        if host.moshFamily != "auto" { object["moshFamily"] = host.moshFamily }
        if let value = host.moshPorts { object["moshPorts"] = value }
        if let value = host.moshCommand { object["moshCommand"] = value }

        // Version 11, and only when on: Android's writer does the same.
        if host.clipboardWrite { object["clipboardWrite"] = true }

        return object
    }

    private static func encode(_ settings: Settings) -> [String: Any] {
        var object: [String: Any] = [:]

        if let value = settings.confirmExit { object["confirm_exit"] = value }
        if let value = settings.lockTimeoutSeconds { object["lock_timeout_seconds"] = value }
        if let value = settings.invertTerminalScroll { object["invert_terminal_scroll"] = value }
        if let value = settings.nightMode { object["night_mode"] = value }
        if let value = settings.allowScreenshots { object["allow_screenshots"] = value }
        if let value = settings.scrollbackLines { object["scrollback_lines"] = value }
        if let value = settings.terminalFontSize { object["terminal_font_size"] = value }
        if let value = settings.keepScreenOn { object["keep_screen_on"] = value }
        if let value = settings.terminalColorScheme { object["terminal_color_scheme"] = value }
        if let value = settings.historySuggestions { object["history_suggestions"] = value }
        if let value = settings.suggestionsBarSticky { object["suggestions_bar_sticky"] = value }
        if let value = settings.doubleTapAction { object["double_tap_action"] = value }
        if let value = settings.extraKeysBarPinned { object["extra_keys_bar_pinned"] = value }
        if let value = settings.hostSortMode { object["host_sort_mode"] = value }
        if let value = settings.extraBarSelected { object["extra_bar_selected"] = value }
        if let value = settings.extraBarCustom { object["extra_bar_custom"] = ExtraBarJSON.encodeAll(value) }
        if let value = settings.moshSessionMinutes { object["mosh_session_minutes"] = value }
        if let value = settings.terminalBarAutoHide { object["terminal_bar_auto_hide"] = value }
        if let value = settings.terminalHideStatusBar { object["terminal_hide_status_bar"] = value }
        if let value = settings.sftpSortDirsFirst { object["sftp_sort_dirs_first"] = value }
        if let value = settings.tapIsClick { object["tap_is_click"] = value }

        return object
    }
}

// MARK: - Reading

extension BackupArchive {

    /// Parses a backup written by either platform.
    ///
    /// Tolerant on purpose, matching Android's use of `opt…` accessors: an
    /// unknown key is ignored, a missing optional falls back to its default, and
    /// only a host without the fields needed to connect is an error. A backup is
    /// something a user may have hand-edited, and refusing the whole file over
    /// one stray key would be the wrong trade.
    static func decode(_ data: Data) throws -> BackupArchive {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingFailure.notJSON
        }
        guard let rawHosts = root["hosts"] as? [[String: Any]] else {
            throw DecodingFailure.missingHosts
        }

        var archive = BackupArchive(
            version: root["version"] as? Int ?? 1,
            exportedAt: root["exported_at"] as? String ?? ""
        )

        archive.groups = (root["groups"] as? [[String: Any]] ?? []).compactMap { raw in
            guard let name = raw["name"] as? String, !name.isEmpty else { return nil }
            return Group(
                name: name,
                color: raw["color"] as? Int ?? HostGroup.swatches[0],
                position: raw["position"] as? Int
            )
        }

        archive.hosts = try rawHosts.enumerated().map { index, raw in
            guard let label = raw["label"] as? String,
                  let hostname = raw["hostname"] as? String,
                  let username = raw["username"] as? String
            else { throw DecodingFailure.malformedHost(index: index) }

            return HostEntry(
                label: label,
                hostname: hostname,
                port: raw["port"] as? Int ?? 22,
                username: username,
                agentForwarding: raw["agentForwarding"] as? Bool ?? false,
                jumpMode: raw["jumpMode"] as? String ?? Host.JumpMode.simple.rawValue,
                sftpStartMode: raw["sftpStartMode"] as? String ?? Host.SFTPStartMode.last.rawValue,
                sftpShowHidden: raw["sftpShowHidden"] as? Bool ?? false,
                allowLegacyCiphers: raw["allowLegacyCiphers"] as? Bool ?? false,
                jumpHosts: nonEmpty(raw["jumpHosts"]),
                jumpHostIdList: nonEmpty(raw["jumpHostIdList"]),
                portForwardings: nonEmpty(raw["portForwardings"]),
                sftpStartDir: nonEmpty(raw["sftpStartDir"]),
                group: nonEmpty(raw["group"]),
                keyLabel: nonEmpty(raw["keyLabel"]),
                color: raw["color"] as? Int,
                position: raw["position"] as? Int,
                // Written by Android as a JSON number too large for `Int` on a
                // 32-bit read, so it is taken as `Int64` and not as `Int`.
                lastConnected: (raw["lastConnected"] as? NSNumber)?.int64Value,
                connectCount: raw["connectCount"] as? Int ?? 0,
                // Absent in backups up to version 7, where no host could have
                // mosh on, and absent in 8 and later for a host that left the
                // three settings alone.
                mosh: raw["mosh"] as? Bool ?? false,
                moshFamily: nonEmpty(raw["moshFamily"]) ?? "auto",
                moshPorts: nonEmpty(raw["moshPorts"]),
                moshCommand: nonEmpty(raw["moshCommand"]),
                // Absent up to version 10, and off is the only safe reading of
                // a silence. Anything but a real `true` is a silence too.
                clipboardWrite: raw["clipboardWrite"] as? Bool ?? false
            )
        }

        if let rawSettings = root["settings"] as? [String: Any] {
            archive.settings = Settings(
                confirmExit: rawSettings["confirm_exit"] as? Bool,
                lockTimeoutSeconds: rawSettings["lock_timeout_seconds"] as? Int,
                invertTerminalScroll: rawSettings["invert_terminal_scroll"] as? Bool,
                nightMode: rawSettings["night_mode"] as? Int,
                allowScreenshots: rawSettings["allow_screenshots"] as? Bool,
                scrollbackLines: rawSettings["scrollback_lines"] as? Int,
                terminalFontSize: rawSettings["terminal_font_size"] as? Int,
                keepScreenOn: rawSettings["keep_screen_on"] as? Bool,
                terminalColorScheme: rawSettings["terminal_color_scheme"] as? Int,
                historySuggestions: rawSettings["history_suggestions"] as? Bool,
                suggestionsBarSticky: rawSettings["suggestions_bar_sticky"] as? Bool,
                doubleTapAction: rawSettings["double_tap_action"] as? Int,
                extraKeysBarPinned: rawSettings["extra_keys_bar_pinned"] as? Bool,
                hostSortMode: rawSettings["host_sort_mode"] as? Int,
                extraBarSelected: rawSettings["extra_bar_selected"] as? String,
                extraBarCustom: (rawSettings["extra_bar_custom"] as? [Any]).map(ExtraBarJSON.decodeAll),
                moshSessionMinutes: rawSettings["mosh_session_minutes"] as? Int,
                terminalBarAutoHide: rawSettings["terminal_bar_auto_hide"] as? Bool,
                terminalHideStatusBar: rawSettings["terminal_hide_status_bar"] as? Bool,
                sftpSortDirsFirst: rawSettings["sftp_sort_dirs_first"] as? Bool,
                tapIsClick: rawSettings["tap_is_click"] as? Bool
            )
        }

        return archive
    }

    /// An empty string means "not set" in the Android file, which writes `""`
    /// for a field it has nothing for rather than omitting it in every case.
    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }
}
