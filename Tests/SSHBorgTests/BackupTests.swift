// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest

@testable import SSHBorg

/// Checks the backup format against the Android app's, and the merge rules
/// against the ways an import can lose something.
///
/// The parsing tests read a file in the shape the Android writer produces rather
/// than one this app wrote: a reader tested only against our own writer would
/// agree with our own mistakes, and the whole point of this format is that the
/// other platform can read it.
final class BackupTests: XCTestCase {

    private var database: AppDatabase!
    private var hosts: HostRepository!
    private var groups: HostGroupRepository!
    private var keys: SSHKeyRepository!
    private var preferences: AppPreferences!
    private var service: BackupService!

    override func setUpWithError() throws {
        database = try AppDatabase.makeInMemory()
        hosts = HostRepository(database)
        groups = HostGroupRepository(database)
        keys = SSHKeyRepository(database)

        // A suite of its own, so the test never reads or writes the real defaults.
        let suiteName = "backup-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        preferences = AppPreferences(defaults: defaults)

        service = BackupService(hosts: hosts, groups: groups, keys: keys, preferences: preferences)
    }

    // MARK: - The Android file

    /// Written by SSHBorg for Android. Note `jumpHosts: ""`, which that writer
    /// emits for an unset field, and the absence of any credential.
    private let androidBackup = """
    {
      "version": 3,
      "exported_at": "2026-07-20T10:31:02.418Z",
      "groups": [
        { "name": "Work", "color": -1499549 },
        { "name": "Home", "color": -12417548 }
      ],
      "hosts": [
        {
          "label": "gateway",
          "hostname": "gw.example.com",
          "port": 2222,
          "username": "admin",
          "agentForwarding": true,
          "jumpMode": "simple",
          "sftpStartMode": "home",
          "allowLegacyCiphers": false,
          "group": "Work",
          "color": -1499549
        },
        {
          "label": "backend",
          "hostname": "10.0.0.5",
          "port": 22,
          "username": "deploy",
          "agentForwarding": false,
          "jumpMode": "simple",
          "sftpStartMode": "last",
          "allowLegacyCiphers": true,
          "jumpHosts": "gw.example.com:2222",
          "portForwardings": "5432:localhost:5432",
          "group": "Work"
        },
        {
          "label": "nas",
          "hostname": "nas.local",
          "port": 22,
          "username": "alice",
          "agentForwarding": false,
          "jumpMode": "simple",
          "sftpStartMode": "fixed",
          "sftpStartDir": "/volume1",
          "allowLegacyCiphers": false,
          "jumpHosts": ""
        }
      ],
      "settings": {
        "confirm_exit": true,
        "lock_timeout_seconds": 300,
        "scrollback_lines": 5000,
        "terminal_font_size": 16,
        "night_mode": 2,
        "terminal_color_scheme": 1,
        "double_tap_action": 2,
        "history_suggestions": false,
        "suggestions_bar_sticky": true,
        "keep_screen_on": true,
        "invert_terminal_scroll": false,
        "allow_screenshots": false
      }
    }
    """

    func testReadsABackupWrittenByAndroid() throws {
        let archive = try BackupArchive.decode(Data(androidBackup.utf8))

        XCTAssertEqual(archive.version, 3)
        XCTAssertEqual(archive.exportedAt, "2026-07-20T10:31:02.418Z")
        XCTAssertEqual(archive.groups.map(\.name), ["Work", "Home"])
        XCTAssertEqual(archive.hosts.count, 3)

        let gateway = archive.hosts[0]
        XCTAssertEqual(gateway.port, 2222)
        XCTAssertTrue(gateway.agentForwarding)
        XCTAssertEqual(gateway.group, "Work")
        XCTAssertEqual(gateway.sftpStartMode, "home")

        let backend = archive.hosts[1]
        XCTAssertEqual(backend.jumpHosts, "gw.example.com:2222")
        XCTAssertEqual(backend.portForwardings, "5432:localhost:5432")
        XCTAssertTrue(backend.allowLegacyCiphers)

        // Android writes "" for a field it has nothing for; that is not a value.
        XCTAssertNil(archive.hosts[2].jumpHosts)
        XCTAssertEqual(archive.hosts[2].sftpStartDir, "/volume1")

        XCTAssertEqual(archive.settings?.lockTimeoutSeconds, 300)
        XCTAssertEqual(archive.settings?.nightMode, 2)
        XCTAssertEqual(archive.settings?.historySuggestions, false)
    }

    /// Older files predate groups and settings and must still load.
    func testReadsAVersionOneBackup() throws {
        let old = """
        { "version": 1, "hosts": [
            { "label": "a", "hostname": "a.example", "username": "u" } ] }
        """

        let archive = try BackupArchive.decode(Data(old.utf8))

        XCTAssertEqual(archive.hosts.count, 1)
        XCTAssertEqual(archive.hosts[0].port, 22)
        XCTAssertEqual(archive.hosts[0].jumpMode, "simple")
        XCTAssertTrue(archive.groups.isEmpty)
        XCTAssertNil(archive.settings)
    }

    func testRejectsSomethingThatIsNotABackup() {
        XCTAssertThrowsError(try BackupArchive.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try BackupArchive.decode(Data("{}".utf8))) { error in
            XCTAssertEqual(error as? BackupArchive.DecodingFailure, .missingHosts)
        }
    }

    func testRejectsAHostWithoutTheFieldsNeededToConnect() {
        let broken = """
        { "version": 3, "hosts": [ { "label": "a", "username": "u" } ] }
        """
        XCTAssertThrowsError(try BackupArchive.decode(Data(broken.utf8))) { error in
            XCTAssertEqual(error as? BackupArchive.DecodingFailure, .malformedHost(index: 0))
        }
    }

    // MARK: - Round trip

    func testWritingAndReadingBackGivesTheSameArchive() throws {
        let original = try BackupArchive.decode(Data(androidBackup.utf8))
        let reparsed = try BackupArchive.decode(try original.jsonData())

        XCTAssertEqual(original, reparsed)
    }

    /// The dotfile choice is per-host and travels with the host, as it does on
    /// Android — where the field arrived with backup format 5.
    func testDotfileVisibilityTravelsWithTheHost() async throws {
        _ = try await hosts.save(
            Host(label: "nas", hostname: "nas.example", username: "u", sftpShowHidden: true)
        )
        _ = try await hosts.save(
            Host(label: "gw", hostname: "gw.example", username: "u")
        )

        let exported = try await service.export()
        let text = String(decoding: try exported.jsonData(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"sftpShowHidden\""))

        let reparsed = try BackupArchive.decode(try exported.jsonData())
        let byLabel = Dictionary(uniqueKeysWithValues: reparsed.hosts.map { ($0.label, $0) })
        XCTAssertEqual(byLabel["nas"]?.sftpShowHidden, true)
        XCTAssertEqual(byLabel["gw"]?.sftpShowHidden, false)
    }

    /// A file written before the field existed — every Android backup up to
    /// format 4, and every one this app wrote before today — must still load,
    /// with dotfiles hidden.
    func testABackupWithoutTheFieldHidesDotfiles() throws {
        let archive = try BackupArchive.decode(Data(androidBackup.utf8))
        XCTAssertFalse(archive.hosts.contains { $0.sftpShowHidden })
    }

    /// A null field is omitted, not written as `null`: Android's reader uses
    /// `optString`, which turns a JSON null into the string "null".
    func testUnsetFieldsAreOmittedRatherThanNull() throws {
        let archive = BackupArchive(
            exportedAt: "2026-07-20T10:31:02.418Z",
            hosts: [BackupArchive.HostEntry(label: "a", hostname: "a.example", username: "u")]
        )

        let text = String(decoding: try archive.jsonData(), as: UTF8.self)

        XCTAssertFalse(text.contains("null"), "a null leaked into the file:\n\(text)")
        XCTAssertFalse(text.contains("jumpHosts"))
        XCTAssertFalse(text.contains("color"))
    }

    /// The file must never be able to carry a secret.
    func testExportContainsNoCredentials() async throws {
        _ = try await hosts.save(
            Host(
                label: "secret",
                hostname: "h.example",
                username: "u",
                password: "hunter2",
                encryptedPassword: "AAAA-encrypted",
                knownHostsEntry: "h.example ssh-ed25519 AAAA"
            )
        )

        let text = String(decoding: try await service.export().jsonData(), as: UTF8.self)

        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("AAAA-encrypted"))
        XCTAssertFalse(text.contains("knownHostsEntry"))
        XCTAssertFalse(text.contains("keyId"))
    }

    // MARK: - Restoring into a populated database

    func testRestoreInsertsHostsAndGroups() async throws {
        let archive = try BackupArchive.decode(Data(androidBackup.utf8))
        let result = try await service.restore(archive)

        XCTAssertEqual(result.inserted, 3)
        XCTAssertEqual(result.updated, 0)

        let stored = try await hosts.fetchAll()
        XCTAssertEqual(Set(stored.map(\.label)), ["gateway", "backend", "nas"])

        let storedGroups = try await groups.fetchAll()
        XCTAssertEqual(Set(storedGroups.map(\.name)), ["Work", "Home"])

        let backend = try XCTUnwrap(stored.first { $0.label == "backend" })
        let work = try XCTUnwrap(storedGroups.first { $0.name == "Work" })
        XCTAssertEqual(backend.groupId, work.id)
        XCTAssertEqual(backend.portForwardings, "5432:localhost:5432")
    }

    /// Importing the same file twice must update, not duplicate.
    func testRestoreIsIdempotent() async throws {
        let archive = try BackupArchive.decode(Data(androidBackup.utf8))

        _ = try await service.restore(archive)
        let second = try await service.restore(archive)

        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(second.updated, 3)
        let storedHosts = try await hosts.fetchAll()
        let storedGroups = try await groups.fetchAll()
        XCTAssertEqual(storedHosts.count, 3)
        XCTAssertEqual(storedGroups.count, 2)
    }

    /// Credentials are not in the file, so re-importing must never remove them.
    func testRestoreKeepsCredentialsAndHistory() async throws {
        _ = try await hosts.save(
            Host(
                label: "gateway",
                hostname: "gw.example.com",
                port: 2222,
                username: "admin",
                keyId: nil,
                password: "kept",
                encryptedPassword: "kept-encrypted",
                lastConnected: 1_700_000_000_000
            )
        )

        let archive = try BackupArchive.decode(Data(androidBackup.utf8))
        _ = try await service.restore(archive)

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "gateway" })
        XCTAssertEqual(reloaded.password, "kept")
        XCTAssertEqual(reloaded.encryptedPassword, "kept-encrypted")
        XCTAssertEqual(reloaded.lastConnected, 1_700_000_000_000)
    }

    /// A pinned key belongs to one endpoint. Same endpoint, keep it.
    func testPinnedHostKeySurvivesWhenTheEndpointIsUnchanged() async throws {
        _ = try await hosts.save(
            Host(
                label: "gateway",
                hostname: "gw.example.com",
                port: 2222,
                username: "admin",
                knownHostsEntry: "gw.example.com ssh-ed25519 PINNED"
            )
        )

        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "gateway" })
        XCTAssertEqual(reloaded.knownHostsEntry, "gw.example.com ssh-ed25519 PINNED")
    }

    /// Different endpoint: the old pin would refuse every future connection to
    /// the new target, so it has to go rather than linger.
    func testPinnedHostKeyIsDroppedWhenTheImportRepointsTheHost() async throws {
        _ = try await hosts.save(
            Host(
                label: "gateway",
                hostname: "old.example.com",
                port: 22,
                username: "admin",
                knownHostsEntry: "old.example.com ssh-ed25519 STALE"
            )
        )

        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "gateway" })
        XCTAssertEqual(reloaded.hostname, "gw.example.com")
        XCTAssertNil(reloaded.knownHostsEntry, "a stale pin was carried over to a new endpoint")
    }

    /// The hops' keys follow the chain that produced them.
    func testJumpHostKeysAreDroppedWhenTheChainChanges() async throws {
        _ = try await hosts.save(
            Host(
                label: "backend",
                hostname: "10.0.0.5",
                username: "deploy",
                jumpHosts: "someone.else:22",
                jumpHostKeys: "someone.else ssh-ed25519 STALE"
            )
        )

        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "backend" })
        XCTAssertEqual(reloaded.jumpHosts, "gw.example.com:2222")
        XCTAssertNil(reloaded.jumpHostKeys)
    }

    func testJumpHostKeysSurviveAnUnchangedChain() async throws {
        _ = try await hosts.save(
            Host(
                label: "backend",
                hostname: "10.0.0.5",
                username: "deploy",
                jumpHosts: "gw.example.com:2222",
                jumpHostKeys: "gw.example.com ssh-ed25519 GOOD"
            )
        )

        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "backend" })
        XCTAssertEqual(reloaded.jumpHostKeys, "gw.example.com ssh-ed25519 GOOD")
    }

    /// A host naming a group the file does not list still gets grouped.
    func testGroupNamedOnlyByAHostIsRecreated() async throws {
        let file = """
        { "version": 3, "hosts": [
            { "label": "a", "hostname": "a.example", "username": "u", "group": "Orphan" } ] }
        """

        _ = try await service.restore(try BackupArchive.decode(Data(file.utf8)))

        let fetchedGroup = try await groups.fetch(name: "Orphan")
        let allHosts = try await hosts.fetchAll()
        let group = try XCTUnwrap(fetchedGroup)
        let host = try XCTUnwrap(allHosts.first)
        XCTAssertEqual(host.groupId, group.id)
        XCTAssertEqual(group.color, HostGroup.swatches[0])
    }

    func testExistingGroupKeepsItsIdentityAndTakesTheNewColour() async throws {
        let existing = try await groups.save(HostGroup(name: "Work", color: HostGroup.swatches[3]))

        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        let fetched = try await groups.fetch(name: "Work")
        let reloaded = try XCTUnwrap(fetched)
        XCTAssertEqual(reloaded.id, existing.id, "the group was recreated instead of updated")
        XCTAssertEqual(reloaded.color, -1_499_549)
    }

    // MARK: - Settings

    func testSettingsRoundTripThroughPreferences() async throws {
        _ = try await service.restore(try BackupArchive.decode(Data(androidBackup.utf8)))

        XCTAssertTrue(preferences.confirmExit)
        XCTAssertEqual(preferences.lockTimeoutSeconds, 300)
        XCTAssertEqual(preferences.scrollbackLines, 5000)
        XCTAssertEqual(preferences.terminalFontSize, 16)
        XCTAssertEqual(preferences.nightMode, .dark)
        XCTAssertEqual(preferences.terminalColorScheme, .light)
        XCTAssertEqual(preferences.doubleTapAction, .tabTwice)
        XCTAssertFalse(preferences.historySuggestions)
        XCTAssertTrue(preferences.suggestionsBarSticky)
    }

    /// A hand-edited file must not be able to make the app unusable.
    func testAbsurdSettingsAreClamped() async throws {
        let file = """
        { "version": 3, "hosts": [],
          "settings": { "terminal_font_size": 400, "scrollback_lines": -5,
                        "lock_timeout_seconds": -10, "night_mode": 99 } }
        """

        _ = try await service.restore(try BackupArchive.decode(Data(file.utf8)))

        XCTAssertLessThanOrEqual(preferences.terminalFontSize, AppPreferences.Limits.maxTerminalFontSize)
        XCTAssertEqual(preferences.scrollbackLines, AppPreferences.Limits.minScrollbackLines)
        XCTAssertGreaterThanOrEqual(preferences.lockTimeoutSeconds, 0)
        // An unknown enum value falls back rather than being stored as-is.
        XCTAssertEqual(preferences.nightMode, .followSystem)
    }

    /// The bars a user built travel with the rest of the settings, in the
    /// Android shape — that is the whole reason the file exists.
    func testCustomBarsTravelInTheBackup() async throws {
        let mine = ExtraBar(
            id: "custom:travelling",
            name: "Travelling",
            rows: [ExtraBarRow(keys: [.special(.esc), .modifier(.ctrl), .action(.switchBar)], fit: true)],
            fontScale: .medium
        )
        preferences.customExtraBars = [mine]
        preferences.extraBarSelectedID = mine.id

        let archive = try await service.export()
        let reparsed = try BackupArchive.decode(try archive.jsonData())

        XCTAssertEqual(reparsed.settings?.extraBarCustom, [mine])
        XCTAssertEqual(reparsed.settings?.extraBarSelected, mine.id)
    }

    /// The format number is the one thing in this file that describes the file
    /// itself. It sat at 3 while `keyLabel` was already being written once, so
    /// it gets checked rather than assumed.
    func testTheVersionSaysWhatTheFileActuallyCarries() async throws {
        let archive = try await service.export()
        XCTAssertEqual(archive.version, 10)
    }

    // MARK: - The mosh fields, carried for Android's sake

    /// Backup 8 added the per-host switch and 9 the three settings. Nothing in
    /// this app acts on them; they travel because a field this app drops is a
    /// field the user loses by passing a backup through it.
    func testTheMoshFieldsTravelBothWays() async throws {
        var vps = Host(label: "vps", hostname: "vps.example", username: "u")
        vps.mosh = true
        vps.moshFamily = "ipv4"
        vps.moshPorts = "60010-60020"
        vps.moshCommand = "/usr/local/bin/mosh-server"
        _ = try await hosts.save(vps)
        _ = try await hosts.save(Host(label: "plain", hostname: "plain.example", username: "u"))

        let exported = try await service.export()
        let text = String(decoding: try exported.jsonData(), as: UTF8.self)
        let reparsed = try BackupArchive.decode(try exported.jsonData())
        let byLabel = Dictionary(uniqueKeysWithValues: reparsed.hosts.map { ($0.label, $0) })

        let entry = try XCTUnwrap(byLabel["vps"])
        XCTAssertTrue(entry.mosh)
        XCTAssertEqual(entry.moshFamily, "ipv4")
        XCTAssertEqual(entry.moshPorts, "60010-60020")
        XCTAssertEqual(entry.moshCommand, "/usr/local/bin/mosh-server")

        // The switch is written for every host, even off, because restoring over
        // a host that has it on must turn it off again: a backup is what the
        // hosts were, not a set of things to add. The other three are written
        // only when they say something, which is Android's rule for them.
        XCTAssertEqual(byLabel["plain"]?.mosh, false)
        XCTAssertEqual(occurrences(of: "\"mosh\"", in: text), 2)
        XCTAssertEqual(occurrences(of: "\"moshFamily\"", in: text), 1)
        XCTAssertEqual(occurrences(of: "\"moshPorts\"", in: text), 1)
        XCTAssertEqual(occurrences(of: "\"moshCommand\"", in: text), 1)

        // And back in, over the hosts that are already there.
        _ = try await service.restore(reparsed)
        let stored = try await hosts.fetchAll()
        let restored = try XCTUnwrap(stored.first { $0.label == "vps" })
        XCTAssertTrue(restored.mosh)
        XCTAssertEqual(restored.moshFamily, "ipv4")
        XCTAssertEqual(restored.moshPorts, "60010-60020")
        XCTAssertEqual(restored.moshCommand, "/usr/local/bin/mosh-server")
    }

    /// Every backup up to version 7, where no host could have mosh at all.
    func testAnOlderBackupLeavesMoshOff() throws {
        let archive = try BackupArchive.decode(Data(androidBackup.utf8))

        XCTAssertFalse(archive.hosts.contains { $0.mosh })
        XCTAssertTrue(archive.hosts.allSatisfy { $0.moshFamily == "auto" })
        XCTAssertTrue(archive.hosts.allSatisfy { $0.moshPorts == nil })
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    // MARK: - The host list order (#16)

    func testTheOrderAndTheUsageDataTravel() async throws {
        var group = HostGroup(name: "servers", color: HostGroup.swatches[2])
        group.position = 3
        let savedGroup = try await groups.save(group)

        var host = Host(label: "one", hostname: "h.example.com", username: "u")
        host.groupId = savedGroup.id
        host.position = 2
        host.lastConnected = 1_700_000_000_000
        host.connectCount = 5
        _ = try await hosts.save(host)

        let reparsed = try BackupArchive.decode(try await service.export().jsonData())
        let entry = try XCTUnwrap(reparsed.hosts.first { $0.label == "one" })
        XCTAssertEqual(entry.position, 2)
        XCTAssertEqual(entry.lastConnected, 1_700_000_000_000)
        XCTAssertEqual(entry.connectCount, 5)
        XCTAssertEqual(reparsed.groups.first { $0.name == "servers" }?.position, 3)
    }

    /// Android omits `connectCount` when it is zero, so a host nobody has
    /// connected to carries neither counter nor timestamp.
    func testAnUnusedHostCarriesNoUsageFields() async throws {
        _ = try await hosts.save(Host(label: "fresh", hostname: "h", username: "u"))

        let data = try await service.export().jsonData()
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let raw = try XCTUnwrap((root["hosts"] as? [[String: Any]])?.first)
        XCTAssertNil(raw["connectCount"])
        XCTAssertNil(raw["lastConnected"])
        XCTAssertNil(raw["position"])
    }

    /// A backup knows the habits of the device it was taken on, not of this
    /// one. Restoring it must not rearrange a list the user arranged by hand,
    /// nor reset a counter this install earned.
    func testLocalOrderAndUsageWinOverTheFile() async throws {
        var local = Host(label: "gateway", hostname: "gw.example.com", port: 2222, username: "admin")
        local.position = 9
        local.lastConnected = 1_800_000_000_000
        local.connectCount = 12
        _ = try await hosts.save(local)

        let json = """
        { "version": 7, "hosts": [
            { "label": "gateway", "hostname": "gw.example.com", "port": 2222, "username": "admin",
              "position": 0, "lastConnected": 1700000000000, "connectCount": 3 }
        ] }
        """
        _ = try await service.restore(try BackupArchive.decode(Data(json.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "gateway" })
        XCTAssertEqual(reloaded.position, 9)
        XCTAssertEqual(reloaded.lastConnected, 1_800_000_000_000)
        // The larger of the two: both sides counted real connections.
        XCTAssertEqual(reloaded.connectCount, 12)
    }

    /// The other half of the same rule: what this install has never recorded,
    /// the file may fill in.
    func testTheFileFillsInWhatThisInstallNeverRecorded() async throws {
        _ = try await hosts.save(Host(label: "gateway", hostname: "gw.example.com", port: 2222, username: "admin"))

        let json = """
        { "version": 7, "hosts": [
            { "label": "gateway", "hostname": "gw.example.com", "port": 2222, "username": "admin",
              "position": 4, "lastConnected": 1700000000000, "connectCount": 3 }
        ] }
        """
        _ = try await service.restore(try BackupArchive.decode(Data(json.utf8)))

        let all = try await hosts.fetchAll()
        let reloaded = try XCTUnwrap(all.first { $0.label == "gateway" })
        XCTAssertEqual(reloaded.position, 4)
        XCTAssertEqual(reloaded.lastConnected, 1_700_000_000_000)
        XCTAssertEqual(reloaded.connectCount, 3)
    }

    func testTheListOrderSettingTravels() async throws {
        preferences.hostSortMode = .popular
        let reparsed = try BackupArchive.decode(try await service.export().jsonData())
        preferences.hostSortMode = .alphabetical

        _ = try await service.restore(reparsed)
        XCTAssertEqual(preferences.hostSortMode, .popular)
    }

    /// A backup written before the order existed must restore without placing
    /// or unplacing anything.
    func testAnOlderBackupCarriesNoOrder() throws {
        let json = """
        { "version": 6, "hosts": [
            { "label": "a", "hostname": "h", "username": "u" }
        ], "groups": [ { "name": "g", "color": 1 } ] }
        """
        let archive = try BackupArchive.decode(Data(json.utf8))
        XCTAssertNil(archive.hosts[0].position)
        XCTAssertNil(archive.hosts[0].lastConnected)
        XCTAssertEqual(archive.hosts[0].connectCount, 0)
        XCTAssertNil(archive.groups[0].position)
    }

    /// A backup written before the bars existed must still restore, and must
    /// not blank out the bars this device has.
    func testAnOlderBackupLeavesTheBarsAlone() async throws {
        let mine = ExtraBar(id: "custom:kept", name: "Kept", rows: [ExtraBarRow(keys: [.special(.tab)])])
        preferences.customExtraBars = [mine]

        let file = """
        { "version": 5, "hosts": [], "settings": { "confirm_exit": true } }
        """
        _ = try await service.restore(try BackupArchive.decode(Data(file.utf8)))

        XCTAssertEqual(preferences.customExtraBars, [mine])
    }

    /// Settings absent from the file leave the current ones alone.
    func testMissingSettingsAreNotOverwritten() async throws {
        preferences.terminalFontSize = 18

        let file = """
        { "version": 3, "hosts": [], "settings": { "confirm_exit": true } }
        """
        _ = try await service.restore(try BackupArchive.decode(Data(file.utf8)))

        XCTAssertEqual(preferences.terminalFontSize, 18)
        XCTAssertTrue(preferences.confirmExit)
    }
}
