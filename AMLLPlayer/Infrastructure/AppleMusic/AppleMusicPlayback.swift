import Combine
import Foundation
import MediaPlayer

// MusicKit's system player async methods lack Swift 6 actor annotations.
// All app access stays inside this MainActor adapter; do not export the player.
@preconcurrency import MusicKit

enum AppleMusicSongMapping {
    static func catalog(_ song: Song, scope: MusicResourceScope) -> MusicCatalogItem {
        .init(spotifyID: song.id.rawValue, kind: .track, name: song.title, subtitle: song.artistName,
              artworkURL: song.artwork?.url(width: 1000, height: 1000),
              availability: song.playParameters == nil ? .metadataOnly : .available,
              track: .init(durationMS: Int((song.duration ?? 0) * 1000), artists: [.init(id: "", name: song.artistName)],
                           album: nil, isrc: song.isrc), service: .appleMusic, scope: scope, publicURL: song.url,
              catalogID: scope == .catalog ? song.id.rawValue : nil)
    }

    static func playback(_ song: Song) -> PlaybackItem {
        let scope: MusicResourceScope = song.id.rawValue.hasPrefix("i.") ? .library : .catalog
        return .init(id: song.id.rawValue, uri: "applemusic:\(scope.rawValue):track:\(song.id.rawValue)",
                     title: song.title, artists: [song.artistName], albumTitle: song.albumTitle,
                     artworkURL: song.artwork?.url(width: 1000, height: 1000), duration: song.duration ?? 0,
                     isEpisode: false, isAdvertisement: false, isrc: song.isrc,
                     service: .appleMusic, resourceScope: scope,
                     catalogID: scope == .catalog ? song.id.rawValue : nil)
    }
}

/// Observes the system player. stop/enterBackground only stop observation;
/// neither disconnect nor a source switch pauses or clears the Music app queue.
@MainActor
final class AppleMusicPlayback: MusicPlaybackProviding {
    let playbackSnapshots: AsyncStream<PlaybackSnapshot>
    private let continuation: AsyncStream<PlaybackSnapshot>.Continuation
    private let session: AppleMusicSession
    private let localLibrary: AppleMusicLocalLibraryStore
    private let systemArtwork = AppleMusicSystemArtwork()
    private var polling: Task<Void, Never>?
    private var observationGeneration = UUID()
    private var notificationTask: Task<Void, Never>?
    private var lastMetadataRead: TimeInterval = -.infinity
    var lyricsVisible = false {
        didSet {
            if lyricsVisible, !oldValue, polling != nil {
                startPolling()
            }
        }
    }
    private var subscriptions = Set<AnyCancellable>()
    private var mpNotificationsActive = false
    private var enabled = false
    private var foreground = false
    private var backgroundLyricsEnabled = false
    private var activeObservation: Bool { foreground || backgroundLyricsEnabled }
    private var commandGeneration = UUID()
    private var previous: PlaybackSnapshot?
    private var revision: UInt64 = 0
    private var pendingSeek: (target: Double, trackURI: String, requestedAt: Double)?
    private var knownEntryID: String?
    private var requestedStoreSong: MusicCatalogItem?
    private var upNext: [MusicCatalogItem] = []
    private var appended: [MusicCatalogItem] = []
    private(set) var knownContext: MusicResourceID?
    private var player: SystemMusicPlayer {
        .shared
    }
    private var mpPlayer: MPMusicPlayerController {
        .systemMusicPlayer
    }
    private var usesMediaPlayer: Bool {
        session.mode == .webAlternative
    }

    init(session: AppleMusicSession, localLibrary: AppleMusicLocalLibraryStore = AppleMusicLocalLibraryStore()) {
        self.session = session
        self.localLibrary = localLibrary
        let stream = AsyncStream<PlaybackSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        playbackSnapshots = stream.stream
        continuation = stream.continuation
        systemArtwork.onReady = { [weak self] in
            guard let self else { return }
            self.requestSample(self.observationGeneration)
        }
    }

    deinit { notificationTask?.cancel(); polling?.cancel(); continuation.finish() }

    func start() {
        enabled = true; schedule()
    }

    func stop() {
        enabled = false
        backgroundLyricsEnabled = false
        commandGeneration = UUID()
        stopObservation()
        previous = nil
        pendingSeek = nil
        systemArtwork.reset()
        upNext.removeAll()
        appended.removeAll()
        knownEntryID = nil
        requestedStoreSong = nil
        knownContext = nil
    }

    func enterForeground() {
        foreground = true; schedule()
    }

    func enterBackground() {
        foreground = false
        if !backgroundLyricsEnabled {
            stopObservation()
        }
    }

    func setBackgroundLyricsEnabled(_ enabled: Bool) {
        guard backgroundLyricsEnabled != enabled else { return }
        backgroundLyricsEnabled = enabled
        if enabled {
            schedule()
        } else if !foreground {
            stopObservation()
        }
    }

    private func stopObservation() {
        polling?.cancel()
        polling = nil
        observationGeneration = UUID()
        notificationTask?.cancel()
        notificationTask = nil
        lastMetadataRead = -.infinity
        subscriptions.removeAll()
        if mpNotificationsActive {
            mpPlayer.endGeneratingPlaybackNotifications()
            mpNotificationsActive = false
        }
    }

    private func schedule() {
        guard enabled, activeObservation, session.currentState.connected, polling == nil else { return }
        let generation = observationGeneration
        if usesMediaPlayer {
            let player = mpPlayer
            let center = NotificationCenter.default
            for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange,
                         Notification.Name.MPMusicPlayerControllerPlaybackStateDidChange] {
                center.publisher(for: name, object: player)
                    .sink { @Sendable [weak self] _ in
                        Task { @MainActor in self?.requestSample(generation) }
                    }
                    .store(in: &subscriptions)
            }
            player.beginGeneratingPlaybackNotifications()
            mpNotificationsActive = true
        } else {
            player.state.objectWillChange.sink { @Sendable [weak self] in
                Task { @MainActor in self?.requestSample(generation) }
            }.store(in: &subscriptions)
            player.queue.objectWillChange.sink { @Sendable [weak self] in
                Task { @MainActor in self?.requestSample(generation, queueChanged: true) }
            }.store(in: &subscriptions)
        }
        startPolling()
    }

    private func requestSample(_ generation: UUID, queueChanged: Bool = false) {
        guard generation == observationGeneration, enabled, activeObservation else { return }
        if queueChanged { knownContext = nil }
        guard notificationTask == nil else { return }
        notificationTask = Task { [weak self] in
            // Queue and state changes often arrive together, before the player commits them.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self, generation == observationGeneration else { return }
            notificationTask = nil
            sample()
        }
    }

    private func startPolling(afterSeek: Bool = false) {
        polling?.cancel()
        polling = Task { [weak self] in
            if afterSeek { try? await Task.sleep(for: .milliseconds(250)) }
            while !Task.isCancelled {
                guard let interval = self?.poll() else { return }
                do { try await Task.sleep(for: .milliseconds(interval)) } catch { return }
            }
        }
    }

    private func poll() -> Int? {
        guard enabled, activeObservation, session.currentState.connected else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let previous, pendingSeek == nil,
           !AppleMusicSampling.needsMetadata(previous: previous, lastRead: lastMetadataRead, now: now) {
            let position = usesMediaPlayer ? mpPlayer.currentPlaybackTime : player.playbackTime
            if AppleMusicSampling.needsResync(previous, time: position, now: ProcessInfo.processInfo.systemUptime) {
                // A discontinuity may also mean the song or play state changed.
                sample()
            } else {
                emitSample(item: previous.item, entryID: knownEntryID, time: position,
                           isPlaying: previous.isPlaying, playbackRate: previous.playbackRate,
                           shuffleEnabled: previous.shuffleEnabled, repeatMode: previous.repeatMode)
            }
        } else {
            sample()
        }
        return AppleMusicSampling.intervalMS(playing: previous?.isPlaying == true, foreground: foreground,
                                             needsPreciseClock: lyricsVisible || backgroundLyricsEnabled,
                                             seeking: pendingSeek != nil)
    }

    // Paused snapshots are deduplicated. Confirm with the active player on rollback.
    var roomPlayerStopped: Bool {
        if usesMediaPlayer {
            let status = mpPlayer.playbackState
            return status == .stopped || status == .paused
        }
        let status = player.state.playbackStatus
        return status == .stopped || status == .paused
    }

    func refresh() async throws {
        try requireConnection(); sample()
    }

    func play() async throws {
        try requireConnection()
        if usesMediaPlayer {
            mpPlayer.play()
        } else {
            try await player.play()
        }
        sample()
    }

    func pause() async throws {
        try requireConnection()
        if usesMediaPlayer {
            mpPlayer.pause()
        } else {
            player.pause()
        }
        sample()
    }

    func seek(to position: TimeInterval) async throws {
        try requireConnection()
        guard position.isFinite, let previous, let track = previous.item, previous.restrictions.canSeek else {
            throw MusicServiceError.unsupportedOperation
        }
        let target = min(previous.duration, max(0, position))
        pendingSeek = (target, track.uri, ProcessInfo.processInfo.systemUptime)
        if usesMediaPlayer {
            mpPlayer.currentPlaybackTime = target
        } else {
            player.playbackTime = target
        }
        sample()
        if polling != nil, pendingSeek != nil { startPolling(afterSeek: true) }
    }

    func skipNext() async throws {
        try requireConnection()
        if usesMediaPlayer {
            mpPlayer.skipToNextItem()
        } else {
            try await player.skipToNextEntry()
        }
        sample()
    }

    func skipPrevious() async throws {
        try requireConnection()
        if usesMediaPlayer {
            mpPlayer.skipToPreviousItem()
        } else {
            try await player.skipToPreviousEntry()
        }
        sample()
    }

    func setShuffle(_ enabled: Bool) async throws {
        try requireConnection()
        if usesMediaPlayer {
            mpPlayer.shuffleMode = enabled ? .songs : .off
        } else {
            player.state.shuffleMode = enabled ? .songs : .off
        }
        sample()
    }

    func setRepeat(_ mode: MusicRepeatMode) async throws {
        try requireConnection()
        if usesMediaPlayer {
            switch mode {
            case .off: mpPlayer.repeatMode = .none
            case .all: mpPlayer.repeatMode = .all
            case .one: mpPlayer.repeatMode = .one
            }
        } else {
            switch mode { case .off: player.state.repeatMode = MusicKit.MusicPlayer.RepeatMode.none
            case .all: player.state.repeatMode = .all
            case .one: player.state.repeatMode = .one }
        }
        sample()
    }

    func play(item: MusicCatalogItem, context: MusicResourceID?, position: Int?) async throws {
        try await play(item: item, context: context, position: position, shuffled: false)
    }

    func playShuffled(_ item: MusicCatalogItem) async throws {
        guard [.album, .playlist].contains(item.kind) else { throw MusicServiceError.unsupportedOperation }
        try await play(item: item, context: nil, position: nil, shuffled: true)
    }

    private func play(item: MusicCatalogItem, context: MusicResourceID?, position: Int?, shuffled: Bool) async throws {
        if usesMediaPlayer {
            try await playWithMediaPlayer(item: item, context: context, position: position, shuffled: shuffled)
            return
        }
        try session.requireCatalog()
        guard session.currentState.capabilities.canPlayCatalog || item.scope == .library else { throw MusicServiceError.musicSubscriptionRequired }
        guard item.service == .appleMusic, item.canPlay else { throw MusicCatalogError.unavailable }
        let token = commandGeneration
        let connection = session.connectionID
        guard let resource = context ?? item.resource else { throw MusicCatalogError.unavailable }
        let queue: MusicKit.MusicPlayer.Queue
        switch resource.kind {
        case .playlist:
            let playlist = try await resolvePlaylist(resource)
            if let position {
                let loaded = try await playlist.with([.entries])
                guard let entries = loaded.entries, let entry = try await entryAt(position, in: entries) else { throw MusicCatalogError.unavailable }
                queue = MusicKit.MusicPlayer.Queue(playlist: loaded, startingAt: entry)
            } else {
                queue = MusicKit.MusicPlayer.Queue(for: [playlist])
            }
        case .album:
            let album = try await resolveAlbum(resource)
            if let position {
                let loaded = try await album.with([.tracks])
                guard let tracks = loaded.tracks, let track = try await entryAt(position, in: tracks) else { throw MusicCatalogError.unavailable }
                queue = MusicKit.MusicPlayer.Queue(album: loaded, startingAt: track)
            } else {
                queue = MusicKit.MusicPlayer.Queue(for: [album])
            }
        case .track: queue = try await MusicKit.MusicPlayer.Queue(for: [resolveSong(resource)])
        case .station:
            let response = try await MusicCatalogResourceRequest<Station>(matching: \.id, equalTo: MusicItemID(resource.rawValue)).response()
            guard let station = response.items.first else { throw MusicCatalogError.unavailable }
            queue = MusicKit.MusicPlayer.Queue(for: [station])
        case .artist, .musicVideo: throw MusicServiceError.unsupportedOperation
        }
        try Task.checkCancellation()
        guard token == commandGeneration, connection == session.connectionID, enabled, session.currentState.capabilities.canBrowse else { throw CancellationError() }
        player.state.shuffleMode = shuffled ? .songs : .off
        player.queue = queue
        try await player.play()
        guard token == commandGeneration else { throw CancellationError() }
        upNext.removeAll()
        appended.removeAll()
        knownContext = shuffled ? nil : (context ?? item.resource)
        knownEntryID = player.queue.currentEntry?.id
        sample()
    }

    private func playWithMediaPlayer(
        item: MusicCatalogItem,
        context: MusicResourceID?,
        position: Int?,
        shuffled: Bool
    ) async throws {
        try session.requireCatalog()
        guard item.service == .appleMusic, item.canPlay else { throw MusicCatalogError.unavailable }
        let token = commandGeneration
        let connection = session.connectionID
        guard let resource = context ?? item.resource else { throw MusicCatalogError.unavailable }

        let descriptor: MPMusicPlayerQueueDescriptor
        switch resource.kind {
        case .track:
            descriptor = try await resolveTrackDescriptor(item: item, resource: resource)
        case .album, .playlist:
            descriptor = try await resolveCollectionDescriptor(
                item: item,
                resource: resource,
                position: position,
                shuffled: shuffled
            )
        case .station:
            guard let storeID = AppleMusicLocalLibraryStore.validStoreID(resource.rawValue) else {
                throw MusicCatalogError.unavailable
            }
            descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: [storeID])
        case .artist, .musicVideo:
            throw MusicServiceError.unsupportedOperation
        }

        try Task.checkCancellation()
        guard token == commandGeneration,
              connection == session.connectionID,
              enabled,
              session.currentState.capabilities.canBrowse
        else {
            throw CancellationError()
        }
        mpPlayer.shuffleMode = shuffled ? .songs : .off
        requestedStoreSong = resource.kind == .track && item.scope == .catalog ? item : nil
        mpPlayer.setQueue(with: descriptor)
        try await mpPlayer.prepareToPlay()
        guard token == commandGeneration, connection == session.connectionID, enabled else {
            throw CancellationError()
        }
        mpPlayer.play()
        upNext.removeAll()
        appended.removeAll()
        knownContext = shuffled ? nil : (context ?? item.resource)
        knownEntryID = mpPlayer.nowPlayingItem.map { String($0.persistentID) }
        sample()
    }

    func enqueue(_ item: MusicCatalogItem, next: Bool) async throws {
        try session.requireCatalog()
        guard let resource = item.resource, resource.service == .appleMusic, resource.kind == .track else { throw MusicServiceError.unsupportedOperation }
        let token = commandGeneration
        let connection = session.connectionID
        if usesMediaPlayer {
            let descriptor = try await resolveTrackDescriptor(item: item, resource: resource)
            try Task.checkCancellation()
            guard token == commandGeneration, connection == session.connectionID, enabled else { throw CancellationError() }
            if next {
                mpPlayer.prepend(descriptor)
            } else {
                mpPlayer.append(descriptor)
            }
            recordInsertion(item, next: next)
            return
        }
        let song = try await resolveSong(resource)
        try Task.checkCancellation()
        guard token == commandGeneration, connection == session.connectionID, enabled else { throw CancellationError() }
        try await player.queue.insert(song, position: next ? .afterCurrentEntry : .tail)
        guard token == commandGeneration, connection == session.connectionID else { throw CancellationError() }
        recordInsertion(item, next: next)
    }

    private func resolveTrackDescriptor(
        item: MusicCatalogItem,
        resource: MusicResourceID,
        allowTitleFallback: Bool = true
    ) async throws -> MPMusicPlayerQueueDescriptor {
        if let persistentID = AppleMusicLocalLibraryStore.persistentID(from: resource.rawValue),
           let song = localLibrary.findSong(persistentID: persistentID)
        {
            if !song.isCloudItem {
                return MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: [song]))
            }
            if let storeID = AppleMusicLocalLibraryStore.validStoreID(song.playbackStoreID) {
                return MPMusicPlayerStoreQueueDescriptor(storeIDs: [storeID])
            }
            return MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: [song]))
        }
        if let storeID = AppleMusicLocalLibraryStore.validStoreID(
            item.catalogID ?? (resource.scope == .catalog ? resource.rawValue : nil)
        ) {
            return MPMusicPlayerStoreQueueDescriptor(storeIDs: [storeID])
        }
        if resource.scope == .library,
           session.currentState.webAccountAuthenticated,
           let resolvedID = try await resolveWebLibrarySongCatalogID(resource: resource)
        {
            return MPMusicPlayerStoreQueueDescriptor(storeIDs: [resolvedID])
        }
        if allowTitleFallback, let local = localLibrary.findSong(title: item.name, artist: item.subtitle) {
            return MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: [local]))
        }
        throw MusicCatalogError.unavailable
    }

    private func resolveCollectionDescriptor(
        item: MusicCatalogItem,
        resource: MusicResourceID,
        position: Int?,
        shuffled: Bool
    ) async throws -> MPMusicPlayerQueueDescriptor {
        if let persistentID = AppleMusicLocalLibraryStore.persistentID(from: resource.rawValue) {
            guard let collection = localLibrary.findCollection(kind: resource.kind, persistentID: persistentID),
                  !collection.items.isEmpty
            else {
                throw MusicCatalogError.unavailable
            }
            let descriptor = MPMusicPlayerMediaItemQueueDescriptor(itemCollection: collection)
            if !shuffled, let position, collection.items.indices.contains(position) {
                descriptor.startItem = collection.items[position]
            }
            return descriptor
        }
        let pairs = try await fetchWebCollectionTrackStoreIDs(resource: resource)
        if !pairs.isEmpty {
            let storeIDs = pairs.map(\.storeID)
            let descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: storeIDs)
            if !shuffled {
                if let position, let matched = pairs.first(where: { $0.position == position })?.storeID {
                    descriptor.startItemID = matched
                } else if item.kind == .track,
                          let itemStoreID = AppleMusicLocalLibraryStore.validStoreID(item.catalogID),
                          storeIDs.contains(itemStoreID)
                {
                    descriptor.startItemID = itemStoreID
                }
            }
            return descriptor
        }
        let fallbackName = item.kind == .track ? (item.albumName ?? "") : item.name
        if let collection = localLibrary.findCollection(kind: resource.kind, name: fallbackName, subtitle: item.subtitle),
           !collection.items.isEmpty
        {
            let descriptor = MPMusicPlayerMediaItemQueueDescriptor(itemCollection: collection)
            if !shuffled, let position, collection.items.indices.contains(position) {
                descriptor.startItem = collection.items[position]
            }
            return descriptor
        }
        throw MusicCatalogError.unavailable
    }

    private func resolveWebLibrarySongCatalogID(resource: MusicResourceID) async throws -> String? {
        let storefront = session.currentState.storefront ?? "us"
        let path = try AppleMusicAPI.resourcePath(resource, storefront: storefront)
        let request = try AppleMusicAPI.request(path, parameters: [.init(name: "include", value: "catalog")])
        let data = try await session.api.send(request)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let first = (root?["data"] as? [[String: Any]])?.first else { return nil }
        let attrs = first["attributes"] as? [String: Any]
        let playParams = attrs?["playParams"] as? [String: Any]
        if let catalogID = AppleMusicLocalLibraryStore.validStoreID(playParams?["catalogId"] as? String) {
            return catalogID
        }
        let relationships = first["relationships"] as? [String: Any]
        let catalogData = (relationships?["catalog"] as? [String: Any])?["data"] as? [[String: Any]]
        return AppleMusicLocalLibraryStore.validStoreID(catalogData?.first?["id"] as? String)
    }

    private func fetchWebCollectionTrackStoreIDs(resource: MusicResourceID) async throws -> [(position: Int, storeID: String)] {
        let storefront = session.currentState.storefront ?? "us"
        let path = try AppleMusicAPI.resourcePath(resource, storefront: storefront) + "/tracks"
        var nextRequest: URLRequest? = try AppleMusicAPI.request(path, parameters: [.init(name: "limit", value: "100")])
        var pairs: [(position: Int, storeID: String)] = []
        var totalSeen = 0
        while let currentRequest = nextRequest, totalSeen < 200 {
            try Task.checkCancellation()
            let data = try await session.api.send(currentRequest)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["data"] as? [[String: Any]]
            else {
                break
            }
            for entry in rows {
                let entryIndex = totalSeen
                totalSeen += 1
                let type = entry["type"] as? String
                if type != nil, type != "songs", type != "library-songs" {
                    continue
                }
                let attrs = entry["attributes"] as? [String: Any]
                let playParams = attrs?["playParams"] as? [String: Any]
                let rawID = (playParams?["catalogId"] as? String) ?? (type == "songs" ? (entry["id"] as? String) : nil)
                if let storeID = AppleMusicLocalLibraryStore.validStoreID(rawID) {
                    pairs.append((position: entryIndex, storeID: storeID))
                }
            }
            if totalSeen >= 200 {
                break
            }
            if let currentURL = currentRequest.url,
               let nextURL = try AppleMusicAPI.next(root["next"] as? String, from: currentURL)
            {
                nextRequest = URLRequest(url: nextURL)
            } else {
                nextRequest = nil
            }
        }
        return pairs
    }

    func resolveSong(_ resource: MusicResourceID) async throws -> Song {
        try session.requireCatalog()
        if resource.scope == .library {
            var request = MusicLibraryRequest<Song>()
            request.filter(matching: \.id, equalTo: MusicItemID(resource.rawValue))
            guard let song = try await request.response().items.first else { throw MusicCatalogError.unavailable }
            return song
        }
        let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(resource.rawValue))
        guard let song = try await request.response().items.first else { throw MusicCatalogError.unavailable }
        return song
    }

    func resolvePlaylist(_ resource: MusicResourceID) async throws -> Playlist {
        try session.requireCatalog()
        if resource.scope == .library {
            var request = MusicLibraryRequest<Playlist>()
            request.filter(matching: \.id, equalTo: MusicItemID(resource.rawValue))
            guard let item = try await request.response().items.first else { throw MusicCatalogError.unavailable }
            return item
        }
        guard let item = try await MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(resource.rawValue)).response().items.first else { throw MusicCatalogError.unavailable }
        return item
    }

    private func resolveAlbum(_ resource: MusicResourceID) async throws -> Album {
        try session.requireCatalog()
        if resource.scope == .library {
            var request = MusicLibraryRequest<Album>()
            request.filter(matching: \.id, equalTo: MusicItemID(resource.rawValue))
            guard let item = try await request.response().items.first else { throw MusicCatalogError.unavailable }
            return item
        }
        guard let item = try await MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(resource.rawValue)).response().items.first else { throw MusicCatalogError.unavailable }
        return item
    }

    private func entryAt<T: MusicItem>(_ position: Int, in collection: MusicItemCollection<T>) async throws -> T? {
        guard position >= 0 else { return nil }
        var batch = collection
        var offset = 0
        while true {
            try Task.checkCancellation()
            if position < offset + batch.count {
                return Array(batch)[position - offset]
            }
            offset += batch.count
            guard batch.hasNextBatch, let next = try await batch.nextBatch(limit: 100), !next.isEmpty else { return nil }
            batch = next
        }
    }

    private func recordInsertion(_ item: MusicCatalogItem, next: Bool) {
        if next { upNext.insert(item, at: 0) } else { appended.append(item) }
    }

    // SystemMusicPlayer cannot enumerate another application's queue. Only reconstruct
    // ordered collections started here, with an unambiguous current store ID.
    func roomQueueSnapshot(current: MusicCatalogItem?) async throws -> [MusicCatalogItem] {
        let first = upNext, last = appended
        guard let context = knownContext, [.playlist, .album].contains(context.kind),
              !context.rawValue.hasPrefix(AppleMusicLocalLibraryStore.localIDPrefix),
              let current, let id = current.catalogID ?? (current.scope == .catalog ? current.spotifyID : nil)
        else { return first + last }
        let ids: [String]
        do {
            ids = try await fetchWebCollectionTrackStoreIDs(resource: context).map(\.storeID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return first + last
        }
        guard context == knownContext, first == upNext, last == appended else { throw RoomPlaybackIssue.changed }
        guard let index = ids.firstIndex(of: id), index == ids.lastIndex(of: id) else { return first + last }
        let remaining = ids.dropFirst(index + 1).map { storeID in
            MusicCatalogItem(spotifyID: storeID, kind: .track, name: "", subtitle: "", artworkURL: nil,
                             availability: .available, service: .appleMusic, catalogID: storeID)
        }
        return first + remaining + last
    }

    func restorePaused(_ current: MusicCatalogItem, pending: [MusicCatalogItem], position: Double) async throws {
        let token = commandGeneration, connection = session.connectionID
        func check() throws {
            try Task.checkCancellation()
            guard enabled, token == commandGeneration, connection == session.connectionID else { throw CancellationError() }
        }
        try check()
        if usesMediaPlayer {
            // Resolve every local/library ID before replacing anything. Never silently drop a track.
            var descriptors: [MPMusicPlayerQueueDescriptor] = []
            var storeIDs: [String] = []
            func flushStoreIDs() {
                guard !storeIDs.isEmpty else { return }
                descriptors.append(MPMusicPlayerStoreQueueDescriptor(storeIDs: storeIDs))
                storeIDs.removeAll()
            }
            for item in [current] + pending {
                if let id = AppleMusicLocalLibraryStore.validStoreID(
                    item.catalogID ?? (item.scope == .catalog ? item.spotifyID : nil)
                ) {
                    storeIDs.append(id)
                } else {
                    flushStoreIDs()
                    guard let resource = item.resource else { throw RoomPlaybackIssue.unknown }
                    let descriptor = try await resolveTrackDescriptor(item: item, resource: resource, allowTitleFallback: false)
                    try check()
                    descriptors.append(descriptor)
                }
            }
            flushStoreIDs()
            guard let first = descriptors.first else { throw RoomPlaybackIssue.unknown }
            mpPlayer.setQueue(with: first)
            try await mpPlayer.prepareToPlay()
            try check()
            mpPlayer.pause()
            for descriptor in descriptors.dropFirst() { mpPlayer.append(descriptor) }
            mpPlayer.currentPlaybackTime = position
            knownEntryID = mpPlayer.nowPlayingItem.map { String($0.persistentID) }
        } else {
            guard let resource = current.resource else { throw RoomPlaybackIssue.unknown }
            let song = try await resolveSong(resource)
            try check()
            player.queue = MusicKit.MusicPlayer.Queue(for: [song])
            try await player.prepareToPlay()
            try check()
            player.pause()
            player.playbackTime = position
            knownEntryID = player.queue.currentEntry?.id
            appended.removeAll()
            for item in pending {
                try check()
                try await enqueue(item, next: false)
            }
        }
        knownContext = current.resource
        upNext.removeAll()
        appended = pending
        sample()
    }

    private func sample() {
        guard enabled, activeObservation, session.currentState.connected else { return }
        lastMetadataRead = ProcessInfo.processInfo.systemUptime
        if usesMediaPlayer {
            sampleMediaPlayer()
            return
        }
        let entry = player.queue.currentEntry
        var item: PlaybackItem?
        if case let .song(song) = entry?.item {
            item = AppleMusicSongMapping.playback(song)
        } else if let entry {
            item = .init(id: entry.id, uri: "applemusic:entry:\(entry.id)", title: entry.title,
                         artists: [entry.subtitle ?? ""], albumTitle: nil,
                         artworkURL: entry.artwork?.url(width: 1000, height: 1000), duration: 0,
                         isEpisode: true, isAdvertisement: false, service: .appleMusic)
        }
        if let current = item {
            if let localURL = systemArtwork.url(for: current) {
                item?.artworkURL = localURL
            }
        } else {
            systemArtwork.reset()
        }
        let time = player.playbackTime
        let playing = player.state.playbackStatus == .playing
        let currentShuffle = player.state.shuffleMode == .songs
        let currentRepeatMode: MusicRepeatMode = player.state.repeatMode == .one
            ? .one
            : (player.state.repeatMode == .all ? .all : .off)
        emitSample(
            item: item,
            entryID: entry?.id,
            time: time,
            isPlaying: playing,
            playbackRate: Double(player.state.playbackRate),
            shuffleEnabled: currentShuffle,
            repeatMode: currentRepeatMode
        )
    }

    private func sampleMediaPlayer() {
        let mpPlayer = self.mpPlayer
        let media = mpPlayer.nowPlayingItem
        var item: PlaybackItem?
        if let media {
            let storeID = AppleMusicLocalLibraryStore.validStoreID(media.playbackStoreID)
            // System metadata can arrive several notifications after a remote queue change.
            // Only fill missing fields when the player has confirmed the exact store ID.
            let fallback = storeID.flatMap { id in
                requestedStoreSong.flatMap { $0.spotifyID == id ? $0 : nil }
            }
            let scope: MusicResourceScope = storeID != nil ? .catalog : .library
            let id = storeID ?? AppleMusicLocalLibraryStore.localID(for: media.persistentID)
            let artistText = (media.artist ?? media.albumArtist ?? fallback?.subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artists: [String] = artistText.isEmpty ? [] : [artistText]
            let rawDuration = media.playbackDuration
            let duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : Double(fallback?.track?.durationMS ?? 0) / 1000
            let current = PlaybackItem(
                id: id,
                uri: "applemusic:\(scope.rawValue):track:\(id)",
                title: media.title ?? fallback?.name ?? String(localized: "未知歌曲"),
                artists: artists,
                albumTitle: media.albumTitle ?? fallback?.albumName,
                artworkURL: nil,
                duration: duration,
                isEpisode: false,
                isAdvertisement: false,
                isrc: fallback?.track?.isrc,
                service: .appleMusic,
                resourceScope: scope,
                catalogID: storeID
            )
            item = current
            if let localURL = systemArtwork.url(for: current, mediaItem: media) {
                item?.artworkURL = localURL
            }
        } else {
            systemArtwork.reset()
        }
        let time = mpPlayer.currentPlaybackTime
        let playing = mpPlayer.playbackState == .playing
        let shuffle = mpPlayer.shuffleMode
        let currentShuffle = shuffle == .songs || shuffle == .albums
        let currentRepeatMode: MusicRepeatMode
        switch mpPlayer.repeatMode {
        case .one: currentRepeatMode = .one
        case .all: currentRepeatMode = .all
        default: currentRepeatMode = .off
        }
        emitSample(
            item: item,
            entryID: media.map { String($0.persistentID) },
            time: time,
            isPlaying: playing,
            playbackRate: Double(mpPlayer.currentPlaybackRate),
            shuffleEnabled: currentShuffle,
            repeatMode: currentRepeatMode
        )
    }

    private func emitSample(
        item: PlaybackItem?,
        entryID: String?,
        time: TimeInterval,
        isPlaying: Bool,
        playbackRate: Double,
        shuffleEnabled: Bool,
        repeatMode: MusicRepeatMode
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let valid = time.isFinite && time >= 0
        let duration = item?.duration ?? 0
        let playing = isPlaying && valid
        let position = valid ? (duration > 0 ? min(time, duration) : time) : 0
        let displaced = previous.map {
            valid && $0.item?.uri == item?.uri && abs(position - PlayerClock(anchor: $0).position(at: now)) > 1
        } ?? false
        if let pendingSeek, pendingSeek.trackURI != item?.uri { self.pendingSeek = nil }
        let resolvedSeek = self.pendingSeek.map {
            // System players may return the pre-seek time on the first read. Wait
            // for a trustworthy read-back or release to the actual clock.
            valid && (abs(position - $0.target) <= 0.25 + min(0.5, max(0, now - $0.requestedAt))
                || now - $0.requestedAt >= 2)
        } ?? false
        if displaced || resolvedSeek {
            revision &+= 1
            pendingSeek = nil
        }
        if knownEntryID != entryID {
            upNext.removeAll()
            appended.removeAll()
            knownContext = nil; knownEntryID = entryID
        }
        if !playing, let previous, previous.item == item, !previous.isPlaying,
           previous.shuffleEnabled == shuffleEnabled,
           previous.repeatMode == repeatMode,
           abs(previous.position - position) < 0.01, !displaced, !resolvedSeek {
            return
        }
        let snapshot = PlaybackSnapshot(item: item, isPlaying: playing, position: position, duration: duration,
                                        device: nil, restrictions: .init(canPause: true, canResume: true, canSeek: duration > 0 && valid,
                                                                         canSkipNext: true, canSkipPrevious: true),
                                        source: .musicKit, sampledAtUptime: now,
                                        playbackRate: playing ? playbackRate : 0, positionRevision: revision,
                                        shuffleEnabled: shuffleEnabled,
                                        repeatMode: repeatMode)
        previous = snapshot
        continuation.yield(snapshot)
    }

    private func requireConnection() throws {
        guard session.currentState.connected else { throw MusicServiceError.musicPermissionDenied }
    }
}
