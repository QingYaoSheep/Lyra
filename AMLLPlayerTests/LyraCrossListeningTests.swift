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
        XCTAssertThrowsError(try RoomRecording.match(source, among: [match, song("3", code: "USABC2512345")]))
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

    func testUncertainQueueDoesNotReleaseBlockUntilConfirmedRemoved() {
        var audit = RoomQueueAudit()
        audit.record("3", accepted: false)
        var update = room
        update.tracks.removeAll { $0.id == "3" }
        update.hasQueue = false
        XCTAssertTrue(audit.batch(update).isEmpty)
        XCTAssertEqual(audit.blocked, ["3"])
        update.hasQueue = true
        _ = audit.batch(update)
        XCTAssertTrue(audit.blocked.isEmpty)
    }

    func testRestoreOnlyAppendsToKnownUnchangedPrefix() throws {
        let saved = ["1", "1", "2"]
        XCTAssertEqual(try RoomRecording.missingTail(saved: saved, current: ["1"]), ["1", "2"])
        XCTAssertEqual(try RoomRecording.missingTail(saved: saved, current: saved), [])
        XCTAssertThrowsError(try RoomRecording.missingTail(saved: saved, current: ["1", "2"]))
        XCTAssertThrowsError(try RoomRecording.missingTail(saved: saved, current: saved + ["3"]))
    }

    func testExpiredSpotifyTokenCannotOpenPrivateCache() {
        let date = Date(timeIntervalSince1970: 1000)
        let token = SpotifyWebToken(accessToken: "access", refreshToken: "renew", expiresAt: date)
        XCTAssertNil(token.cacheIdentity(at: date))
        XCTAssertNil(token.cacheIdentity(at: date.addingTimeInterval(1)))
        XCTAssertEqual(token.cacheIdentity(at: date.addingTimeInterval(-1)), CatalogSnapshotCache.fingerprint("renew"))
    }

    func testClearCacheWaitsForPendingWritesAndRemovesBothShelves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for owner in ["public", "private"] {
            CatalogSnapshotCache(service: .netease, identity: owner, root: root).write(owner, key: .profile)
        }
        let initial = await CatalogSnapshotCache.diskByteCount(root: root)
        XCTAssertGreaterThan(initial, 0)
        try await CatalogSnapshotCache.purgeAllDiskSnapshots(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("LyraShelves.v1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("LyraPublic.v1").path))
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

    func testMultiArtistDiacriticFeatAndTitleWordVersionMatching() throws {
        let appleCombined = song("a1", "不该", artist: "Jay Chou & aMEI", duration: 290_000)
        let netEaseSplit = MusicCatalogItem(
            spotifyID: "n1", kind: .track, name: "不該", subtitle: "周杰伦, 张惠妹", artworkURL: nil,
            availability: .available,
            track: .init(durationMS: 291_500, artists: [.init(id: "1", name: "周杰伦"), .init(id: "2", name: "张惠妹")],
                         album: nil, isrc: nil)
        )
        XCTAssertEqual(try RoomRecording.match(appleCombined, among: [netEaseSplit]), netEaseSplit)

        let beyonceAccent = song("b1", "Halo (feat. Guest)", artist: "Beyoncé", duration: 261_000)
        let beyoncePlain = song("b2", "Halo", artist: "Beyonce", duration: 261_000)
        XCTAssertEqual(try RoomRecording.match(beyonceAccent, among: [beyoncePlain]), beyoncePlain)

        let titleContainsLive = song("c1", "Live Forever", artist: "Oasis", duration: 276_000, code: "GBBKS9400001")
        let localizedISRC = song("c2", "永生", artist: "Oasis", duration: 276_000, code: "GBBKS9400001")
        XCTAssertEqual(try RoomRecording.match(titleContainsLive, among: [localizedISRC]), localizedISRC)

        let liveCN = song("d1", "梦醒 (现场)", artist: "周杰伦")
        let liveEN = song("d2", "梦醒 (Live)", artist: "Jay Chou")
        let studio = song("d3", "梦醒", artist: "Jay Chou")
        XCTAssertEqual(try RoomRecording.match(liveCN, among: [studio, liveEN]), liveEN)
        XCTAssertThrowsError(try RoomRecording.match(liveCN, among: [studio]))
    }

    func testBatchRemovalPreservesOrderAndPrioritizedAuditScansNewTracksFirst() {
        let original = room
        let plan = RoomRecording.batchRemoval(["3", "7"], room: original, fresh: original)
        XCTAssertEqual(plan?.remaining, ["1", "2", "4", "5", "6", "8", "9"])
        XCTAssertEqual(plan?.removed, ["3", "7"])
        XCTAssertNil(RoomRecording.batchRemoval(["1", "3"], room: original, fresh: original))

        var audit = RoomQueueAudit()
        audit.prioritize(["9", "8"])
        XCTAssertEqual(audit.batch(original, limit: 3), ["9", "8", "2"])

        let notice = NetEasePlayback.removalNoticeMessage(
            titles: ["Song A", "Song B", "Song C", "Song D"],
            reasons: ["Apple Music 无法播放这首歌的完整版。"]
        )
        XCTAssertTrue(notice.contains("4 首"))
        XCTAssertLessThanOrEqual(notice.utf16.count, 480)
    }

    func testNetEaseTopLevelPrivilegesAndSpotifyMarketFromToken() throws {
        let response: [String: Any] = [
            "songs": [
                ["id": 101, "name": "Copyright Removed", "dt": 180_000, "ar": [["id": 1, "name": "A"]]],
                ["id": 102, "name": "VIP Only", "dt": 180_000, "ar": [["id": 1, "name": "A"]]],
                ["id": 103, "name": "Playable", "dt": 180_000, "ar": [["id": 1, "name": "A"]]],
            ],
            "privileges": [
                ["id": 101, "st": -200, "pl": 0, "fee": 0],
                ["id": 102, "st": 0, "pl": 0, "fee": 1],
                ["id": 103, "st": 0, "pl": 320_000, "fee": 8],
            ],
        ]
        let decoded = NetEaseDecoder.songs(from: response, authenticated: true)
        XCTAssertEqual(decoded["101"]?.availability, .restricted)
        XCTAssertEqual(decoded["101"]?.explicitPlayability, false)
        XCTAssertEqual(decoded["102"]?.explicitPlayability, false)
        XCTAssertEqual(decoded["103"]?.explicitPlayability, true)

        let trackQueryURL = try SpotifyCatalogHTTPClient.validatedURL(endpoint: MusicCatalogQuery.search("fall", .track).endpoint)
        let trackItems = try XCTUnwrap(URLComponents(url: trackQueryURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(trackItems.first { $0.name == "market" }?.value, "from_token")
    }

    func testNetEaseSessionPersistsCachedProfileBoundToCookieFingerprint() async throws {
        let suite = "LyraNetEaseCache." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = CrossListeningMemoryStore()
        let api = CrossListeningNetEaseAPI()
        let first = NetEaseSession(api: api, store: store, defaults: defaults)
        try await first.importCookie("MUSIC_U=token-a")
        XCTAssertEqual(first.reliableCacheIdentity, "42")

        let relaunched = NetEaseSession(api: api, store: store, defaults: defaults)
        XCTAssertFalse(relaunched.currentState.connected)
        XCTAssertEqual(relaunched.cachedProfile?.id, "42")
        XCTAssertEqual(relaunched.reliableCacheIdentity, "42")

        try store.save(Data("MUSIC_U=token-different".utf8))
        let mismatched = NetEaseSession(api: api, store: store, defaults: defaults)
        XCTAssertNil(mismatched.cachedProfile)
        XCTAssertNil(mismatched.reliableCacheIdentity)

        relaunched.disconnect()
        XCTAssertNil(relaunched.cachedProfile)
        XCTAssertNil(relaunched.reliableCacheIdentity)
    }
}

private final class CrossListeningMemoryStore: SpotifySessionDataStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ value: Data) throws { lock.withLock { data = value } }
    func remove() throws { lock.withLock { data = nil } }
}

@MainActor
private final class CrossListeningNetEaseAPI: NetEaseRequesting {
    func send(_ path: String, _: [String: Any], cookie _: String?) async throws -> NetEaseResponse {
        if path == "/w/nuser/account/get" {
            return .init(object: ["code": 200, "profile": ["userId": 42, "nickname": "Tester"]], cookie: nil)
        }
        return .init(object: ["code": 200], cookie: nil)
    }
    func sendRoom(_ path: String, _ parameters: [String: Any], cookie: String?) async throws -> NetEaseResponse {
        try await send(path, parameters, cookie: cookie)
    }
    func roomCheckToken() async throws -> String { "token" }
}
