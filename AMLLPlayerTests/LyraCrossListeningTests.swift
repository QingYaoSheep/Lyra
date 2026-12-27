import XCTest

@testable import AMLLPlayer

@MainActor
final class LyraCrossListeningTests: XCTestCase {
    private func song(_ id: String, _ title: String = "Fall", artist: String = "Artist",
                      duration: Int = 180_000, code: String? = nil) -> MusicCatalogItem {
        .init(spotifyID: id, kind: .track, name: title, subtitle: artist, artworkURL: nil,
              availability: .available, track: .init(durationMS: duration, artists: [.init(id: "", name: artist)],
                                                     album: nil, isrc: code))
    }

    func testRecordingPrefersUniqueCodeWithoutOverridingVersionsOrDuration() throws {
        let source = song("1", code: "US-ABC-25-12345")
        let match = song("2", "落下", code: "usabc2512345")
        XCTAssertEqual(try RoomRecording.match(source, among: [song("3"), match]), match)
        for other in [song("2", code: "USABC2512346"), song("2", "Fall (Live)", code: "USABC2512345"),
                      song("2", duration: 182001, code: "USABC2512345"), song("2", duration: 0)] {
            XCTAssertThrowsError(try RoomRecording.match(source, among: [other]))
        }
        XCTAssertThrowsError(try RoomRecording.match(source, among: [song("2"), song("3")]))
    }

    func testMetadataRequiresArtistAndUniqueVersion() throws {
        let original = song("1", "夢，醒", artist: "周杰倫")
        let valid = song("2", "梦醒", artist: "Jay Chou", duration: 178000)
        XCTAssertEqual(try RoomRecording.match(original, among: [valid, valid]), valid)
        for item in [song("3", "梦醒", artist: "Another"), song("4", "梦醒 (伴奏)", artist: "周杰伦"),
                     song("5", "梦醒 (粤语)", artist: "周杰伦"), song("6", "梦醒 (Remix)", artist: "周杰伦")] {
            XCTAssertThrowsError(try RoomRecording.match(original, among: [item]))
        }
    }

    private var room: NetEaseListeningRoom {
        let tracks = (1...9).map { NetEaseRoomTrack(id: String($0), businessID: nil) }
        return .init(kind: .duet, id: "123", members: [], tracks: tracks,
                     clock: .init(track: tracks[0], position: 4, playing: true, version: 77, sampledAt: 1), isHost: true)
    }

    func testRemovalRequiresStableOwnedCompleteUniqueSnapshot() {
        let original = room
        XCTAssertEqual(RoomRecording.removal("3", room: original, fresh: original), ["1","2","4","5","6","7","8","9"])
        var changed = original
        changed.clock?.version = 78
        XCTAssertNil(RoomRecording.removal("3", room: original, fresh: changed))
        changed = original
        changed.tracks.swapAt(2, 3)
        XCTAssertNil(RoomRecording.removal("3", room: original, fresh: changed))
        changed = original
        changed.tracks.append(changed.tracks[2])
        XCTAssertNil(RoomRecording.removal("3", room: changed, fresh: changed))
        changed = original
        changed.hasQueue = false
        XCTAssertNil(RoomRecording.removal("3", room: original, fresh: changed))
        changed = original
        changed.isHost = false
        XCTAssertNil(RoomRecording.removal("3", room: original, fresh: changed))
        changed = original
        changed.kind = .group
        XCTAssertNil(RoomRecording.removal("3", room: changed, fresh: changed))
    }

    func testAuditScansTailAndReleasesOnlyResolvedOrRemovedIDs() {
        var audit = RoomQueueAudit()
        XCTAssertEqual(audit.batch(room), ["2","3","4"])
        audit.record("2", accepted: false)
        audit.record("4", accepted: false)
        XCTAssertEqual(audit.batch(room), ["5","6","7"])
        XCTAssertEqual(audit.batch(room), ["8","9"])
        XCTAssertEqual(audit.batch(room), ["2","3","4"])
        audit.record("2", accepted: true)
        XCTAssertEqual(audit.blocked, ["4"])
        var updated = room
        updated.tracks.removeAll { $0.id == "4" }
        _ = audit.batch(updated)
        XCTAssertTrue(audit.blocked.isEmpty)
    }

    func testSpotifyDoesNotInferFullAccessFromSearchOrMissingProduct() throws {
        let profile = try SpotifyCatalogDecoder.profile(Data("{\"id\":\"u\"}".utf8))
        XCTAssertNil(profile.premium)
        var raw: [String: Any] = ["type": "track", "id": "0123456789abcdefghij12"]
        XCTAssertNil(SpotifyCatalogDecoder.item(raw, fallbackID: "").explicitPlayability)
        raw["is_playable"] = false
        XCTAssertEqual(SpotifyCatalogDecoder.item(raw, fallbackID: "").explicitPlayability, false)
        raw["is_playable"] = true
        XCTAssertEqual(SpotifyCatalogDecoder.item(raw, fallbackID: "").explicitPlayability, true)
    }

    func testPersistedSnapshotIsolationExpiryAndPurge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func cache(_ service: MusicServiceID, _ account: String) -> CatalogSnapshotCache {
            CatalogSnapshotCache(service: service, identity: account, root: root)
        }
        let first = cache(.spotify, "first"), other = cache(.netease, "first")
        first.write("first", key: .profile)
        other.write("other", key: .profile)
        first.invalidate(purge: false)
        let hidden = await first.read(.profile, as: String.self)
        let second = await cache(.spotify, "second").read(.profile, as: String.self)
        let reopened = await cache(.spotify, "first").read(.profile, as: String.self)
        XCTAssertNil(hidden)
        XCTAssertNil(second)
        XCTAssertEqual(reopened, "first")
        cache(.spotify, "first").invalidate(purge: true)
        first.write("late", key: .profile)
        let purged = await cache(.spotify, "first").read(.profile, as: String.self)
        let retained = await other.read(.profile, as: String.self)
        XCTAssertNil(purged)
        XCTAssertEqual(retained, "other")
        try expireFiles(in: root)
        let expired = await other.read(.profile, as: String.self)
        XCTAssertNil(expired)
    }

    private func expireFiles(in root: URL) throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let file as URL in files {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
            }
        }
    }

    func testArtworkOwnershipUsesDomainBoundaries() throws {
        XCTAssertEqual(CatalogImageCache.owner(try XCTUnwrap(URL(string: "https://i.scdn.co/image/1"))), .spotify)
        XCTAssertEqual(CatalogImageCache.owner(try XCTUnwrap(URL(string: "https://p1.music.126.net/a"))), .netease)
        XCTAssertNil(CatalogImageCache.owner(try XCTUnwrap(URL(string: "https://i.scdn.co.invalid/image/1"))))
    }
}
