import Foundation
import StoreKit

/// The room owns NetEase IDs only. Player identifiers and personal queues never enter room payloads.
@MainActor
final class RoomPlaybackBridge {
    weak var model: AppModel?
    struct Pair {
        let room: MusicCatalogItem
        let local: MusicCatalogItem
        let expires: TimeInterval
        let owner: UUID
        let roomOwner: UUID
    }

    private enum SystemCatalogEntitlement: Sendable {
        case verified, denied, uncertain
    }

    private struct Backup {
        let current: MusicCatalogItem?
        let position: Double
        let pending: [MusicCatalogItem]
        let identity: UUID
    }

    private var backups: [MusicServiceID: Backup] = [:]
    private var pairs: [String: Pair] = [:]
    private var spotifyPremiumCache: (owner: UUID, premium: Bool?, expires: TimeInterval)?
    private var systemCatalogCache: (region: String, contextID: UUID, result: SystemCatalogEntitlement, expires: TimeInterval)?
    private var epoch = UUID()
    private var loaded: String?
    private var owned = Set<MusicServiceID>()
    private var restoring: Task<Void, Never>?
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var external: Bool { model.map { $0.selectedMusicService != .netease } ?? false }
    var position: Double { model?.progress() ?? 0 }
    var playing: Bool { model?.playbackSnapshot?.isPlaying == true }

    func approved(_ source: MusicServiceID) -> Bool {
        guard source != .netease, let model else { return source == .netease }
        if model.experimentalCrossPlatformSyncEnabled { return true }
        let channel = source == .spotify ? "spotify" : model.appleMusicMode.rawValue
        let approved = Bundle.main.object(forInfoDictionaryKey: "LyraRoomPlaybackApprovals") as? [String]
        return approved?.contains(channel) == true
    }

    func authorize(_ source: MusicServiceID) throws {
        guard source != .netease, let model else { return }
        guard approved(source) else { throw RoomPlaybackIssue.permission }
        let connected = source == .spotify ? model.sessionState.isAuthenticated : model.appleMusicState.connected
        guard connected else {
            throw MusicCatalogError.signInRequired
        }
    }

    private func identity(_ service: MusicServiceID, model: AppModel) -> UUID {
        service == .appleMusic ? model.appleMusicState.contextID : model.spotifyCatalog.accountEpoch
    }

    private func verify(_ token: UUID, model: AppModel, source: MusicServiceID, identity owner: UUID) throws {
        try Task.checkCancellation()
        guard epoch == token, owner == identity(source, model: model),
              model.netEaseSession.currentState.connected else { throw CancellationError() }
        try authorize(source)
    }

    func invalidate() {
        epoch = UUID()
        loaded = nil
        pairs.removeAll()
        spotifyPremiumCache = nil
        systemCatalogCache = nil
        restoring?.cancel()
        restoring = nil
    }

    func discardUncommittedBackup() {
        backups.removeAll()
        owned.removeAll()
        invalidate()
    }

    func capture() async throws {
        guard external, let model else { return }
        if let restoring { await restoring.value }
        let source = model.selectedMusicService
        try authorize(source)
        let owner = identity(source, model: model)
        if backups[source]?.identity == owner { return }
        guard model.playbackSnapshot != nil else { throw RoomPlaybackIssue.device }
        let token = epoch
        let item = model.playbackSnapshot?.item?.roomItem
        guard model.playbackSnapshot?.item == nil || item != nil else { throw RoomPlaybackIssue.unknown }
        let savedPosition = position
        var queue = [MusicCatalogItem]()
        if source == .spotify, let catalog = model.spotifyCatalog.provider as? SpotifyCatalogClient {
            queue = try await catalog.roomQueueSnapshot()
        } else if source == .appleMusic, let player = model.applePlayback as? AppleMusicPlayback {
            queue = try await player.roomQueueSnapshot(current: item)
        }
        try verify(token, model: model, source: source, identity: owner)
        guard source == model.selectedMusicService, item?.spotifyID == model.playbackSnapshot?.item?.id else {
            throw RoomPlaybackIssue.changed
        }
        backups[source] = .init(current: item, position: savedPosition, pending: queue, identity: owner)
    }

    var pending: [MusicCatalogItem] {
        guard let model else { return [] }
        return backups[model.selectedMusicService]?.pending ?? []
    }

    func hostSong() async throws -> MusicCatalogItem {
        guard let model, let item = model.playbackSnapshot?.item?.roomItem else { throw NetEaseRoomError.selectSong }
        let pair = try await match(item, for: model.selectedMusicService)
        guard item.spotifyID == model.playbackSnapshot?.item?.id else { throw RoomPlaybackIssue.changed }
        return pair.room
    }

    func match(_ input: MusicCatalogItem, for source: MusicServiceID) async throws -> Pair {
        guard let model, source != .netease, input.kind == .track,
              input.service == source || input.service == .netease else { throw RoomPlaybackIssue.unknown }
        let token = epoch
        let owner = identity(source, model: model)
        let netID = model.netEaseSession.currentState.contextID
        try verify(token, model: model, source: source, identity: owner)
        for attempt in 0...1 {
            do {
                let pair = try await resolve(input, model: model, source: source)
                try verify(token, model: model, source: source, identity: owner)
                guard netID == model.netEaseSession.currentState.contextID else { throw CancellationError() }
                if source == model.selectedMusicService {
                    if pairs.count >= 300 { pairs = pairs.filter { $0.value.expires > now } }
                    pairs[pair.room.spotifyID] = pair
                }
                return pair
            } catch is CancellationError { throw CancellationError() }
            catch {
                try verify(token, model: model, source: source, identity: owner)
                guard netID == model.netEaseSession.currentState.contextID else { throw CancellationError() }
                if let issue = error as? RoomPlaybackIssue, case .denied = issue { throw issue }
                if attempt == 1 { throw error }
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        throw RoomPlaybackIssue.unknown
    }

    private func resolve(_ input: MusicCatalogItem, model: AppModel, source: MusicServiceID) async throws -> Pair {
        let catalog: any MusicCatalogProviding = source == .spotify ? model.spotifyCatalog.provider : model.appleCatalog
        let local: MusicCatalogItem
        let net: MusicCatalogItem
        if input.service == .netease {
            guard let id = NetEaseRoomInvite.numericID(input.spotifyID),
                  let fresh = try await model.netEaseCatalog.songs([id]).first, fresh.spotifyID == id,
                  fresh.track != nil else { throw RoomPlaybackIssue.unknown }
            net = fresh
            local = try await lookup(fresh, catalog: catalog)
        } else {
            if let id = input.catalogID ?? (input.scope == .catalog ? input.spotifyID : nil) {
                local = try await catalog.detail(kind: .track, id: id).item
                guard local.spotifyID == id else { throw RoomPlaybackIssue.unknown }
            } else if source == .appleMusic, input.scope == .library {
                local = try await lookup(input, catalog: catalog)
            } else { throw RoomPlaybackIssue.unknown }
            net = try await lookup(local, catalog: model.netEaseCatalog)
        }
        try Task.checkCancellation()
        guard local.service == source, net.service == .netease,
              NetEaseRoomInvite.numericID(net.spotifyID) != nil else { throw RoomPlaybackIssue.unknown }
        if source == .spotify {
            let owner = identity(.spotify, model: model)
            let premium: Bool?
            if let cached = spotifyPremiumCache, cached.owner == owner, cached.expires > now {
                premium = cached.premium
            } else {
                let fetched = try await catalog.profile().premium
                spotifyPremiumCache = (owner, fetched, now + 60)
                premium = fetched
            }
            if premium == false { throw RoomPlaybackIssue.denied(.spotify) }
            guard premium == true else { throw RoomPlaybackIssue.unknown }
            guard local.explicitPlayability != nil else { throw RoomPlaybackIssue.unknown }
            guard local.explicitPlayability == true, local.canPlay else { throw RoomPlaybackIssue.denied(.spotify) }
        } else {
            let state = model.appleMusicState
            if !state.capabilities.canPlayCatalog {
                if state.authorization == .authorized, !state.catalogChecking {
                    throw RoomPlaybackIssue.denied(.appleMusic)
                }
                throw RoomPlaybackIssue.unknown
            }
            guard local.scope == .catalog,
                  AppleMusicLocalLibraryStore.validStoreID(local.spotifyID) != nil else { throw RoomPlaybackIssue.unknown }
            if state.mode == .webAlternative {
                guard state.authorization == .authorized, let region = state.storefront else {
                    throw RoomPlaybackIssue.unknown
                }
                let entitlement: SystemCatalogEntitlement
                if let cached = systemCatalogCache, cached.region == region,
                   cached.contextID == state.contextID, cached.expires > now {
                    entitlement = cached.result
                } else {
                    let checked = await Self.systemCatalog(region: region)
                    systemCatalogCache = (region, state.contextID, checked, now + 60)
                    entitlement = checked
                }
                switch entitlement {
                case .verified: break
                case .denied: throw RoomPlaybackIssue.denied(.appleMusic)
                case .uncertain: throw RoomPlaybackIssue.unknown
                }
            }
            guard local.canPlay else { throw RoomPlaybackIssue.denied(.appleMusic) }
        }
        try Task.checkCancellation()
        do { _ = try await model.netEaseCatalog.audio(net.spotifyID, quality: .standard) }
        catch NetEaseError.trialOnly { throw RoomPlaybackIssue.denied(.netease) }
        catch NetEaseError.restricted {
            // A missing URL alone also occurs on transient upstream failures.
            guard net.availability == .restricted || net.explicitPlayability == false else {
                throw RoomPlaybackIssue.unknown
            }
            throw RoomPlaybackIssue.denied(.netease)
        }
        return Pair(room: net, local: local, expires: now + 45, owner: identity(source, model: model),
                    roomOwner: model.netEaseSession.currentState.contextID)
    }

    private nonisolated static func systemCatalog(region: String) async -> SystemCatalogEntitlement {
        let controller = SKCloudServiceController()
        let capabilityOutcome: SystemCatalogEntitlement = await withCheckedContinuation { continuation in
            controller.requestCapabilities { capabilities, error in
                if error != nil {
                    continuation.resume(returning: .uncertain)
                } else if capabilities.contains(.musicCatalogPlayback) {
                    continuation.resume(returning: .verified)
                } else {
                    continuation.resume(returning: .denied)
                }
            }
        }
        guard capabilityOutcome == .verified else { return capabilityOutcome }
        return await withCheckedContinuation { continuation in
            controller.requestStorefrontCountryCode { code, error in
                if error != nil || code == nil {
                    continuation.resume(returning: .uncertain)
                } else if code?.lowercased() == region.lowercased() {
                    continuation.resume(returning: .verified)
                } else {
                    continuation.resume(returning: .uncertain)
                }
            }
        }
    }

    private func lookup(_ input: MusicCatalogItem, catalog: any MusicCatalogProviding) async throws -> MusicCatalogItem {
        if let rawISRC = input.track?.isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !rawISRC.isEmpty {
            if catalog.service == .spotify {
                let page = try await catalog.page(.search("isrc:\(rawISRC)", .track), next: nil)
                if !page.items.isEmpty {
                    return try RoomRecording.match(input, among: page.items.map(\.item))
                }
            } else if let apple = catalog as? AppleMusicCatalog {
                let items = try await apple.songsByISRC(rawISRC)
                if !items.isEmpty {
                    return try RoomRecording.match(input, among: items)
                }
            }
        }
        let artist = input.track?.artists.first?.name ?? input.subtitle
        let page = try await catalog.page(.search(input.name + " " + artist, .track), next: nil)
        return try RoomRecording.match(input, among: page.items.map(\.item))
    }

    func verified(_ id: String) -> Bool {
        guard let model, let pair = pairs[id], model.netEaseSession.currentState.connected,
              pair.local.service == model.selectedMusicService, pair.expires > now,
              pair.owner == identity(pair.local.service, model: model),
              pair.roomOwner == model.netEaseSession.currentState.contextID else { return false }
        return (try? authorize(pair.local.service)) != nil
    }

    func resolveID(_ id: String, for source: MusicServiceID) async throws -> Pair {
        guard let model else { throw CancellationError() }
        if source == model.selectedMusicService, let pair = pairs[id], verified(id) {
            return pair
        }
        guard NetEaseRoomInvite.numericID(id) != nil else { throw RoomPlaybackIssue.unknown }
        return try await match(NetEaseDecoder.missingTrack(id), for: source)
    }

    private func start(_ item: MusicCatalogItem, model: AppModel) async throws {
        guard item.service == model.selectedMusicService, let uri = item.uri else { throw CancellationError() }
        try Task.checkCancellation()
        if item.service == .spotify {
            let device = model.selectedDeviceID ?? model.playbackSnapshot?.device?.id
            guard device != nil, model.playbackSnapshot?.device?.isRestricted != true else { throw RoomPlaybackIssue.device }
            try await model.environment.spotifyPlayback.play(uri: uri, on: device)
        } else {
            try await model.applePlayback.play(item: item, context: nil, position: nil)
        }
    }

    func pause() async throws {
        guard external, let model else { return }
        let token = epoch, player = model.currentPlayback
        try await player.pause()
        for _ in 0..<6 {
            guard token == epoch else { throw CancellationError() }
            try await player.refresh()
            try await Task.sleep(for: .milliseconds(100))
            guard token == epoch else { throw CancellationError() }
            if model.playbackSnapshot?.isPlaying == false { return }
        }
        throw RoomPlaybackIssue.device
    }

    func stopConfirmed(timeoutMS: Int = 600) async -> Bool {
        guard external, let model else { return true }
        let token = epoch, source = model.selectedMusicService
        let sampleBeforeStop = model.playbackSnapshot?.sampledAtUptime
        let player = model.currentPlayback
        try? await player.pause()
        let deadline = now + Double(timeoutMS) / 1000
        while now < deadline, !Task.isCancelled, token == epoch, source == model.selectedMusicService {
            do {
                try await player.refresh()
                guard token == epoch, source == model.selectedMusicService else { return false }
                if let apple = player as? AppleMusicPlayback {
                    if apple.roomPlayerStopped { return true }
                } else if let latest = model.playbackSnapshot, latest.sampledAtUptime != sampleBeforeStop,
                          !latest.isPlaying { return true }
            } catch is CancellationError { return false }
            catch { /* Retry within the same bounded confirmation window. */ }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func sync(_ clock: NetEaseRoomClock?, paused: Bool) async throws {
        guard let model, external else { return }
        try await capture()
        let source = model.selectedMusicService
        let token = epoch, owner = identity(source, model: model)
        let player = model.currentPlayback
        guard let clock else {
            if playing { try await pause() }
            return
        }
        let shouldPlay = clock.playing && !paused
        if playing && (!shouldPlay || (loaded != nil && loaded != clock.track.id)) { try await pause() }
        if loaded != clock.track.id { pairs.removeValue(forKey: clock.track.id) }
        let pair = try await resolveID(clock.track.id, for: source)
        try verify(token, model: model, source: source, identity: owner)
        let item = pair.local
        func sameSong() -> Bool {
            guard let current = model.playbackSnapshot?.item, current.service == source else { return false }
            if (current.catalogID ?? current.id) == item.spotifyID { return true }
            if source == .appleMusic, let currentItem = current.roomItem {
                return (try? RoomRecording.match(item, among: [currentItem])) != nil
            }
            return false
        }
        if !shouldPlay && !sameSong() { loaded = nil; return }
        if paused { return }
        if !sameSong() {
            if playing { try await pause() }
            try verify(token, model: model, source: source, identity: owner)
            owned.insert(source)
            try await start(item, model: model)
            for _ in 0..<10 {
                try verify(token, model: model, source: source, identity: owner)
                try await player.refresh()
                try await Task.sleep(for: .milliseconds(150))
                if sameSong() { break }
            }
            guard sameSong() else { throw RoomPlaybackIssue.device }
        } else if shouldPlay && !playing {
            try await player.play()
        }
        try verify(token, model: model, source: source, identity: owner)
        let target = clock.target(at: now)
        if abs(position - target) > (clock.forceSync || loaded == nil ? 0.25 : 1) {
            try await player.seek(to: target)
        }
        for _ in 0..<6 {
            try await player.refresh()
            try await Task.sleep(for: .milliseconds(150))
            try verify(token, model: model, source: source, identity: owner)
            if sameSong(), playing == shouldPlay, abs(position - clock.target(at: now)) <= 1.25 {
                loaded = clock.track.id
                return
            }
        }
        throw RoomPlaybackIssue.device
    }

    func finish() {
        invalidate()
        defer { backups.removeAll(); owned.removeAll() }
        guard external, let model else { return }
        let source = model.selectedMusicService, shouldRestore = owned.contains(source)
        guard let backup = backups[source], backup.identity == identity(source, model: model) else { return }
        restoring = Task { [weak self, weak model] in
            guard let self, let model, source == model.selectedMusicService else { return }
            let player = model.currentPlayback
            do {
                if playing { try await pause() }
                try Task.checkCancellation()
                guard backup.identity == identity(source, model: model), let current = backup.current else { return }
                guard source == model.selectedMusicService else { return }
                if shouldRestore, let apple = player as? AppleMusicPlayback {
                    try await apple.restorePaused(current, pending: backup.pending, position: backup.position)
                    return
                }
                if shouldRestore {
                    try await start(current, model: model)
                    for _ in 0..<10 {
                        try Task.checkCancellation()
                        guard source == model.selectedMusicService,
                              backup.identity == identity(source, model: model) else { return }
                        try? await player.refresh()
                        if model.playbackSnapshot?.item?.id == current.spotifyID { break }
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    try await player.pause()
                }
                try Task.checkCancellation()
                guard source == model.selectedMusicService,
                      backup.identity == identity(source, model: model) else { throw CancellationError() }
                guard model.playbackSnapshot?.item?.id == current.spotifyID else { throw RoomPlaybackIssue.changed }
                try await player.seek(to: backup.position)
                if shouldRestore, let catalog = model.spotifyCatalog.provider as? SpotifyCatalogClient,
                   !backup.pending.isEmpty {
                    let existing = try await catalog.roomQueueSnapshot()
                    let tail = try RoomRecording.missingTail(saved: backup.pending.map(\.spotifyID),
                                                             current: existing.map(\.spotifyID))
                    for item in backup.pending.suffix(tail.count) {
                        try Task.checkCancellation()
                        guard source == model.selectedMusicService,
                              backup.identity == identity(source, model: model) else { return }
                        try await player.enqueue(item, next: false)
                    }
                }
            } catch is CancellationError {} catch {
                try? await player.pause()
                model.reportRoomError(error)
            }
        }
    }
}
