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

    enum SystemCatalogEntitlement: Sendable {
        case verified(String), denied, uncertain
    }

    private let checkSystemCatalog: @MainActor () async -> SystemCatalogEntitlement

    init(checkSystemCatalog: @escaping @MainActor () async -> SystemCatalogEntitlement = {
        await RoomPlaybackBridge.systemCatalog()
    }) {
        self.checkSystemCatalog = checkSystemCatalog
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
    private var systemCatalogCache: (region: String, contextID: UUID, expires: TimeInterval)?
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
                if let issue = error as? RoomPlaybackIssue {
                    switch issue {
                    case .denied, .subscription, .appleRegion: throw issue
                    default: break
                    }
                }
                if attempt == 1 { throw error }
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        throw RoomPlaybackIssue.unknown
    }

    private func resolve(_ input: MusicCatalogItem, model: AppModel, source: MusicServiceID) async throws -> Pair {
        let catalog: any MusicCatalogProviding = source == .spotify ? model.spotifyCatalog.provider : model.appleCatalog
        let storefront = source == .appleMusic ? try await playbackStorefront(model.appleMusicState) : nil
        try Task.checkCancellation()
        let local: MusicCatalogItem
        let net: MusicCatalogItem
        if input.service == .netease {
            guard let id = NetEaseRoomInvite.numericID(input.spotifyID),
                  let fresh = try await model.netEaseCatalog.songs([id]).first, fresh.spotifyID == id,
                  fresh.track != nil else { throw RoomPlaybackIssue.unknown }
            net = fresh
            local = try await lookup(fresh, catalog: catalog, storefront: storefront)
        } else {
            if let storefront {
                // A library item or pending queue entry may only contain an ID.
                let reference: MusicCatalogItem
                if let track = input.track, track.durationMS > 0, !input.name.isEmpty {
                    reference = input
                } else if let id = input.catalogID ?? (input.scope == .catalog ? input.spotifyID : nil) {
                    reference = try await catalog.detail(kind: .track, id: id).item
                    guard reference.spotifyID == id else { throw RoomPlaybackIssue.unknown }
                } else { throw RoomPlaybackIssue.unknown }
                local = try await lookup(reference, catalog: catalog, storefront: storefront)
            } else if let id = input.catalogID ?? (input.scope == .catalog ? input.spotifyID : nil) {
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
            if premium == false { throw RoomPlaybackIssue.subscription(.spotify) }
            guard premium == true else { throw RoomPlaybackIssue.unknown }
            guard local.explicitPlayability != nil else { throw RoomPlaybackIssue.unknown }
            guard local.explicitPlayability == true, local.canPlay else { throw RoomPlaybackIssue.denied(.spotify) }
        } else {
            guard local.scope == .catalog,
                  AppleMusicLocalLibraryStore.validStoreID(local.spotifyID) != nil else { throw RoomPlaybackIssue.unknown }
            guard local.canPlay else { throw RoomPlaybackIssue.denied(.appleMusic) }
        }
        try Task.checkCancellation()
        do {
            try await verifyNetEaseAudio(net, catalog: model.netEaseCatalog)
        } catch RoomPlaybackIssue.denied(.netease) {
            if pairs[net.spotifyID]?.roomOwner == model.netEaseSession.currentState.contextID {
                pairs.removeValue(forKey: net.spotifyID)
            }
            throw RoomPlaybackIssue.denied(.netease)
        }
        return Pair(room: net, local: local, expires: now + 45, owner: identity(source, model: model),
                    roomOwner: model.netEaseSession.currentState.contextID)
    }

    private func verifyNetEaseAudio(_ song: MusicCatalogItem, catalog: NetEaseCatalog) async throws {
        // A missing standard rendition isn't proof that the recording is unavailable.
        // Both probes require a full, trusted source for this exact NetEase ID.
        guard song.explicitPlayability != false, song.availability != .restricted else {
            throw RoomPlaybackIssue.denied(.netease)
        }
        do {
            do {
                _ = try await catalog.audio(song.spotifyID, quality: .standard)
            } catch let error as NetEaseError where error == .restricted || error == .unavailable {
                try Task.checkCancellation()
                _ = try await catalog.audio(song.spotifyID, quality: .exhigh)
            }
        } catch NetEaseError.trialOnly {
            throw RoomPlaybackIssue.denied(.netease)
        } catch let error as NetEaseError where error == .restricted || error == .unavailable {
            throw RoomPlaybackIssue.netEaseVerification
        }
    }

    // nil means that the selected catalogue already targets the playback storefront.
    private func playbackStorefront(_ state: MusicConnectionState) async throws -> String? {
        guard state.authorization == .authorized, !state.catalogChecking || state.capabilities.canPlayCatalog else {
            throw RoomPlaybackIssue.appleVerification
        }
        guard state.capabilities.canPlayCatalog else { throw RoomPlaybackIssue.subscription(.appleMusic) }
        guard state.mode == .webAlternative else { return nil }
        let region: String
        if let cached = systemCatalogCache, cached.contextID == state.contextID, cached.expires > now {
            region = cached.region
        } else {
            let token = epoch
            let result = await checkSystemCatalog()
            try Task.checkCancellation()
            guard token == epoch, model?.appleMusicState.contextID == state.contextID else { throw CancellationError() }
            switch result {
            case .verified(let raw):
                guard let code = AppleMusicModePreferences.normalizedStorefront(raw) else {
                    throw RoomPlaybackIssue.appleVerification
                }
                region = code
                systemCatalogCache = (code, state.contextID, now + 60)
            case .denied: throw RoomPlaybackIssue.subscription(.appleMusic)
            case .uncertain: throw RoomPlaybackIssue.appleVerification
            }
        }
        if region == state.storefront?.lowercased() { return nil }
        // A public browse region can come from lyrics settings. Never silently
        // substitute a different signed-in web account for the system player.
        guard !state.webAccountAuthenticated else { throw RoomPlaybackIssue.appleRegion }
        return region
    }

    private nonisolated static func systemCatalog() async -> SystemCatalogEntitlement {
        let controller = SKCloudServiceController()
        let allowed: Bool? = await withCheckedContinuation { continuation in
            controller.requestCapabilities { capabilities, error in
                continuation.resume(returning: error == nil ? capabilities.contains(.musicCatalogPlayback) : nil)
            }
        }
        guard let allowed else { return .uncertain }
        guard allowed else { return .denied }
        return await withCheckedContinuation { continuation in
            controller.requestStorefrontCountryCode { code, error in
                if error == nil, let code {
                    continuation.resume(returning: .verified(code))
                } else {
                    continuation.resume(returning: .uncertain)
                }
            }
        }
    }

    private func lookup(_ input: MusicCatalogItem, catalog: any MusicCatalogProviding, storefront: String? = nil) async throws -> MusicCatalogItem {
        if let rawISRC = input.track?.isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !rawISRC.isEmpty {
            if catalog.service == .spotify {
                let page = try await catalog.page(.search("isrc:\(rawISRC)", .track), next: nil)
                if !page.items.isEmpty {
                    return try RoomRecording.match(input, among: page.items.map(\.item))
                }
            } else if let apple = catalog as? AppleMusicCatalog {
                let items = try await apple.songsByISRC(rawISRC, storefront: storefront)
                if !items.isEmpty {
                    return try RoomRecording.match(input, among: items)
                }
            }
        }
        let artist = input.track?.artists.first?.name ?? input.subtitle
        if let storefront {
            guard let apple = catalog as? AppleMusicCatalog else { throw RoomPlaybackIssue.appleRegion }
            let items = try await apple.roomSongs(input.name + " " + artist, storefront: storefront)
            return try RoomRecording.match(input, among: items)
        }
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
        // An outgoing match already verified both accounts. Re-searching in the other
        // direction can be ambiguous even for the recording we just selected.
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
