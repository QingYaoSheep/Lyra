import AVFoundation
import MediaPlayer
import Observation
import SwiftUI

struct NetEaseQueueEntry: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var item: MusicCatalogItem
}
struct NetEaseQueueState: Codable, Sendable {
    var entries: [NetEaseQueueEntry] = []
    var currentID: UUID?
    var position = 0.0
    var shuffle = false
    var repeatMode: MusicRepeatMode = .off
    var shuffleOrder: [UUID]?
}

/// State-transition signature preventing 250ms Now Playing IPC storms while guaranteeing immediate
/// system updates on track change, play/pause, seek, artwork/animated-artwork updates, or drift >= 1.5s.
struct NowPlayingSyncSignature: Equatable, Sendable {
    let trackURI: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let isPlaying: Bool
    let playbackRate: Double
    let positionRevision: UInt64
    let staticArtworkURL: URL?
    let hasStaticArtwork: Bool
    let animated1x1ID: String?
    let animated3x4ID: String?

    static let driftThresholdSeconds: Double = 1.5

    static func shouldPublish(
        previous: NowPlayingSyncSignature?,
        next: NowPlayingSyncSignature,
        previousPosition: Double,
        previousUptime: Double,
        currentPosition: Double,
        currentUptime: Double,
        force: Bool
    ) -> Bool {
        if force || previous != next {
            return true
        }
        let elapsed = max(0, currentUptime - previousUptime)
        let extrapolated = previousPosition + (next.isPlaying ? elapsed * next.playbackRate : 0)
        return abs(currentPosition - extrapolated) >= driftThresholdSeconds
    }
}

@MainActor @Observable final class NetEasePlayback: MusicPlaybackProviding {
    @TaskLocal private static var roomLease: UUID?
    private(set) var queue = NetEaseQueueState()
    private(set) var actualQuality = ""
    @ObservationIgnored private(set) var latestSnapshot: PlaybackSnapshot?
    private(set) var failure: String?
    private(set) var radio: NetEaseRadioState?
    private(set) var isStartingRadio = false
    private(set) var isRefillingRadio = false
    private(set) var radioFailure: String?
    var isPersonalFM: Bool { radio != nil }
    private(set) var listeningRoom: NetEaseListeningRoom?
    private(set) var roomQueue: [MusicCatalogItem] = []
    private(set) var externalRoomTrack: MusicCatalogItem?
    private(set) var roomBusy = false
    private(set) var roomNotice: String?
    let roomActivity: NetEaseRoomActivity
    @ObservationIgnored let bridge = RoomPlaybackBridge()
    @ObservationIgnored private var roomImport: Task<Void, Never>?
    @ObservationIgnored private var audit = RoomQueueAudit()
    @ObservationIgnored private var lastSyncedRoomTrackID: String?
    @ObservationIgnored private var lastNotifiedRemovals: (roomID: String, ids: [String])?
    private var roomPosition: Double { bridge.external ? bridge.position : position }
    private var roomPlaying: Bool { bridge.external ? bridge.playing : intentPlaying }
    var isListeningTogether: Bool { listeningRoom != nil }
    var canEditPersonalQueue: Bool { !isPersonalFM && !isListeningTogether }
    var roomAPI: NetEaseRoomAPI { .init(session: session) }
    @ObservationIgnored private var ordinaryBeforeRoom: NetEaseQueueState?
    @ObservationIgnored private var roomGeneration = UUID()
    @ObservationIgnored private var roomPolling: Task<Void, Never>?
    @ObservationIgnored private var roomSync: Task<Void, Never>?
    @ObservationIgnored private var roomSyncID = UUID()
    @ObservationIgnored private var roomMessageRead: Task<Void, Never>?
    @ObservationIgnored private var roomMessageReadID = UUID()
    @ObservationIgnored private var lastRoomMessageRead = -Double.infinity
    @ObservationIgnored private var roomPausedLocally = false
    @ObservationIgnored private var roomCommandSequence: Int64 = 0
    @ObservationIgnored private var unavailableRoomTrack: NetEaseRoomTrack?
    @ObservationIgnored private var radioGeneration = UUID()
    @ObservationIgnored private var radioTask: Task<Void, Never>?
    var quality: NetEaseQuality {
        didSet { defaults.set(quality.rawValue, forKey: "netease.quality.v1") }
    }
    var savedPlaybackModes: (shuffle: Bool, repeatMode: MusicRepeatMode) {
        let ordinary = ordinaryBeforeRoom ?? radio?.ordinary ?? queue
        return (ordinary.shuffle, ordinary.repeatMode)
    }
    @ObservationIgnored let playbackSnapshots: AsyncStream<PlaybackSnapshot>
    @ObservationIgnored private let continuation: AsyncStream<PlaybackSnapshot>.Continuation
    @ObservationIgnored private let session: NetEaseSession
    @ObservationIgnored private let catalog: NetEaseCatalog
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var player: AVPlayer
    @ObservationIgnored private var nowPlayingSession: MPNowPlayingSession
    @ObservationIgnored private let makeItem: (URL) -> AVPlayerItem
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var queueSaveTask: Task<Void, Never>?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var seekOperation: UUID?
    @ObservationIgnored private var seekWaiter: NativeSeekAwaiter?
    @ObservationIgnored private var pendingSeekRequest: PlaybackSeekRequest?
    @ObservationIgnored private var lastSeekConfirmation: PlaybackSeekConfirmation?
    @ObservationIgnored private var resourceGeneration = UUID()
    @ObservationIgnored private let seekTimeout: Double
    @ObservationIgnored private var selected = false
    @ObservationIgnored private var intentPlaying = false
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var reloads = 0
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var artworkURL: URL?
    @ObservationIgnored private var nowArtwork: MPMediaItemArtwork?
    @ObservationIgnored private var animatedArtworkTask: Task<Void, Never>?
    @ObservationIgnored private var animatedArtworkTrackURI: String?
    @ObservationIgnored private var animatedArtworkSet: LockScreenAnimatedArtworkSet?
    @ObservationIgnored private var cachedAnimated1x1ID: String?
    @ObservationIgnored private var cachedAnimated1x1: Any?
    @ObservationIgnored private var cachedAnimated3x4ID: String?
    @ObservationIgnored private var cachedAnimated3x4: Any?
    @ObservationIgnored private var lastNowPlayingSignature: NowPlayingSyncSignature?
    @ObservationIgnored private var lastNowPlayingPosition = 0.0
    @ObservationIgnored private var lastNowPlayingUptime = 0.0
    @ObservationIgnored private var lastCommandState: (PlaybackRestrictions, Bool)?
    @ObservationIgnored var animatedArtworkResolver: (@MainActor (PlaybackItem) async -> LockScreenAnimatedArtworkSet?)?
    @ObservationIgnored private var saveTicks = 0
    @ObservationIgnored private var lastPosition = 0.0
    @ObservationIgnored private var stallSeconds = 0
    @ObservationIgnored private var resumeAfterInterruption = false
    var currentEntry: NetEaseQueueEntry? { queue.entries.first { $0.id == queue.currentID } }
    var displayedEntries: [NetEaseQueueEntry] {
        guard queue.shuffle, let order = queue.shuffleOrder else { return queue.entries }
        let entries = Dictionary(queue.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { entries[$0] }
    }
    init(session: NetEaseSession, catalog: NetEaseCatalog, defaults: UserDefaults = .standard, player: AVPlayer = AVPlayer(),
         makeItem: @escaping (URL) -> AVPlayerItem = { NetEasePlayback.makeAudioItem($0) }, seekTimeout: Double = 10) {
        self.session = session; self.catalog = catalog; self.defaults = defaults; self.player = player
        let npSession = MPNowPlayingSession(players: [player])
        npSession.automaticallyPublishesNowPlayingInfo = false
        self.nowPlayingSession = npSession
        roomActivity = NetEaseRoomActivity(defaults: defaults)
        self.makeItem = makeItem; self.seekTimeout = seekTimeout
        quality = defaults.string(forKey: "netease.quality.v1").flatMap(NetEaseQuality.init(rawValue:)) ?? .exhigh
        let s = AsyncStream<PlaybackSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        playbackSnapshots = s.stream; continuation = s.continuation
    }
    deinit {
        timer?.cancel(); queueSaveTask?.cancel(); radioTask?.cancel(); artworkTask?.cancel(); animatedArtworkTask?.cancel(); itemObservation?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        roomPolling?.cancel(); roomSync?.cancel(); roomMessageRead?.cancel(); roomImport?.cancel(); continuation.finish()
    }
    var hasCurrentAccount: Bool { account == session.profile?.id }
    func accountChanged() {
        let next = session.profile?.id
        guard account != next else { return }
        deselect(); queue = .init(); radio = nil; account = next; failure = nil; actualQuality = ""
        if let next, defaults === UserDefaults.standard,
           let url = Self.queueFileURL(account: next),
           let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(NetEaseQueueState.self, from: data), saved.entries.count <= 10000 {
            queue = saved
        } else if let next, let data = defaults.data(forKey: "netease.queue.v1." + next),
                  let saved = try? JSONDecoder().decode(NetEaseQueueState.self, from: data), saved.entries.count <= 10000 {
            queue = saved
        }
        if let next, let data = defaults.data(forKey: "netease.radio.v1." + next),
           let saved = try? JSONDecoder().decode(NetEaseRadioState.self, from: data), saved.isValid {
            radio = saved; queue = saved.radio
        }
    }
    func start() {
        accountChanged(); selected = true
        guard timer == nil else { return }
        installNotifications()
        if listeningRoom == nil { resumeStoredRoom() }
        timer = Task { [weak self] in
            var lastPublishedState: (Bool, UUID?, Double)?
            while !Task.isCancelled {
                let sleepDuration: Duration = (self?.intentPlaying == true || self?.seekOperation != nil || self?.isListeningTogether == true)
                    ? .milliseconds(250) : .seconds(1)
                try? await Task.sleep(for: sleepDuration)
                guard !Task.isCancelled, let self else { return }
                let p = position
                let isPlayingNow = seekOperation == nil && intentPlaying && player.timeControlStatus == .playing
                let currentTuple = (isPlayingNow, queue.currentID, p)
                let changedEnough = lastPublishedState.map {
                    $0.0 != currentTuple.0 || $0.1 != currentTuple.1 || abs($0.2 - currentTuple.2) >= 0.05
                } ?? true
                if isPlayingNow || changedEnough || isListeningTogether {
                    publish()
                    lastPublishedState = currentTuple
                }
                if intentPlaying, player.currentItem != nil {
                    if abs(p - lastPosition) < 0.005 { stallSeconds += 1 } else { stallSeconds = 0 }
                    if stallSeconds >= 120 {
                        failure = String(localized: "音源持续缓冲超过 30 秒，请重新播放。")
                        if isListeningTogether { pauseRoomLocally() }
                        else { try? await pause() }
                    }
                } else { stallSeconds = 0 }
                lastPosition = p
                saveTicks += 1
                if saveTicks >= 20, intentPlaying { saveTicks = 0; save() }
            }
        }
    }
    func stop() { deselect() }
    func deselect(keepingRoom: Bool = false) {
        if !keepingRoom {
            cancelRoomWork()
            if listeningRoom != nil { restoreOrdinaryPlayback(forgetRoom: false) }
        }
        cancelRadioWork()
        PlaybackSeekDiagnostics.shared.record("media-deselected")
        generation = UUID(); cancelSeek(); queue.position = position; intentPlaying = false; selected = false
        player.pause(); save(); removeCommands(); MusicAudioSession.releasePlayback()
        timer?.cancel(); timer = nil; itemObservation?.invalidate(); itemObservation = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
        ArtworkAudio.shared.bind(nil); player.replaceCurrentItem(with: nil); lastSeekConfirmation = nil; resourceGeneration = UUID()
        artworkTask?.cancel(); artworkTask = nil; artworkURL = nil; nowArtwork = nil
        clearAnimatedArtworkState()
        publish()
    }
    func enterForeground() {
        if selected {
            start()
            publish(forceNowPlaying: true)
            Task { [weak self] in await self?.synchronizeRoom() }
        }
    }
    func enterBackground() {
        save()
        if selected, MusicAudioSession.ownsPlayback {
            publish(forceNowPlaying: true)
        }
    } // Audio continues; force exact timestamp handoff for Lock Screen / Dynamic Island.
    func refreshLockScreenAnimatedArtwork() {
        guard selected else { return }
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackURI = nil
        clearAnimatedArtworkObjects()
        publish(forceNowPlaying: true)
    }
    func refresh() async throws { publish() }
    func play() async throws {
        if let room = listeningRoom {
            if room.kind == .duet {
                try await sendRoomControl { room in
                    if self.bridge.external, let source = self.bridge.model?.selectedMusicService, let clock = room.clock {
                        _ = try await self.bridge.resolveID(clock.track.id, for: source)
                        try self.checkRoomContext()
                        try await self.sendDuetCommand(room, "PLAY", playing: true, position: clock.position)
                    } else {
                        try await self.sendDuetCommand(room, "PLAY", playing: true, position: self.roomPosition)
                    }
                }
            }
            roomPausedLocally = false
            unavailableRoomTrack = nil
            await synchronizeRoom()
            return
        }
        guard selected, session.currentState.connected, currentEntry != nil else { throw MusicServiceError.noPlayback }
        if player.currentItem == nil || player.currentItem?.status == .failed { try await loadCurrent(position: queue.position, resetRetries: true) }
        else { try activate(); intentPlaying = true; player.play(); publish(); scheduleRadioRefill() }
    }
    func pause() async throws {
        if let room = listeningRoom {
            if room.kind == .duet {
                try await sendRoomControl { room in
                    try await self.sendDuetCommand(room, "PAUSE", playing: false, position: self.roomPosition)
                }
            } else {
                pauseRoomLocally()
                if bridge.external { try await bridge.pause() }
            }
            return
        }
        cancelRadioWork(); generation = UUID(); cancelSeek(); intentPlaying = false; player.pause()
        queue.position = position; save(); publish()
    }
    static func makeAudioItem(_ url: URL) -> AVPlayerItem {
        // FLAC may otherwise estimate byte offsets while reporting the requested time.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        return AVPlayerItem(asset: asset)
    }
    func seek(to target: TimeInterval) async throws {
        if isListeningTogether, bridge.external {
            guard roomRestrictions.canSeek, target.isFinite, target >= 0 else { throw NetEaseRoomError.controlsUnavailable }
            try await sendRoomControl { room in
                try await self.sendDuetCommand(room, "seek", playing: self.roomPlaying, position: target)
            }
            return
        }
        let request = PlaybackSeekRequest(id: UUID(), service: .netease, sourceGeneration: generation,
                                          trackURI: currentEntry?.item.uri ?? "", target: target, entry: .remote,
                                          requestedAt: ProcessInfo.processInfo.systemUptime)
        _ = try await seek(request)
    }
    func seek(_ request: PlaybackSeekRequest) async throws -> PlaybackSeekResult {
        if listeningRoom != nil {
            guard roomRestrictions.canSeek, request.trackURI == currentEntry?.item.uri,
                  request.target.isFinite, request.target >= 0 else { throw NetEaseRoomError.controlsUnavailable }
            let target = duration > 0 ? min(duration, request.target) : request.target
            return try await withRoomOperation {
                guard let room = self.listeningRoom else { throw NetEaseRoomError.roomChanged }
                try await self.sendDuetCommand(room, "seek", playing: self.intentPlaying, position: target)
                return try await self.seekLocally(request)
            }
        }
        return try await seekLocally(request)
    }
    private func seekLocally(_ request: PlaybackSeekRequest) async throws -> PlaybackSeekResult {
        guard request.target.isFinite, request.target >= 0, let entry = currentEntry,
              entry.item.uri == request.trackURI, let item = player.currentItem else { throw MusicServiceError.noPlayback }
        cancelSeek()
        ArtworkAudio.shared.reset()
        let epoch = generation, resource = resourceGeneration
        let value = duration > 0 ? min(request.target, duration) : request.target
        let waiter = NativeSeekAwaiter()
        seekOperation = request.id; seekWaiter = waiter; pendingSeekRequest = request; lastSeekConfirmation = nil
        publish(seekAnchor: position)
        PlaybackSeekDiagnostics.shared.record("media-seek", request: request, actual: position, resource: resource,
                                              duration: item.duration.seconds.isFinite ? item.duration.seconds : nil,
                                              seekableStart: item.seekableTimeRanges.first?.timeRangeValue.start.seconds,
                                              seekableEnd: item.seekableTimeRanges.last.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds })
        do {
            let finished = try await waiter.wait(seconds: seekTimeout) {
                player.seek(to: CMTime(seconds: value, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                    Task { @MainActor [weak self, weak item] in
                        guard let self, let item, self.generation == epoch, self.seekOperation == request.id,
                              self.player.currentItem === item, self.currentEntry?.id == entry.id else {
                            waiter.finish(.failure(CancellationError())); return
                        }
                        waiter.finish(.success(finished))
                    }
                }
            }
            guard epoch == generation, seekOperation == request.id, player.currentItem === item,
                  currentEntry?.id == entry.id else { throw CancellationError() }
            guard finished else { throw CancellationError() }
            let actual = position, sampledAt = ProcessInfo.processInfo.systemUptime
            guard abs(actual - value) <= 0.25 else { throw PlaybackSeekError.inaccurate }
            let confirmation = PlaybackSeekConfirmation(requestID: request.id, sourceGeneration: request.sourceGeneration,
                                                        resourceGeneration: resource, trackURI: request.trackURI,
                                                        target: value, position: actual, sampledAt: sampledAt)
            seekOperation = nil; seekWaiter = nil; pendingSeekRequest = nil
            lastSeekConfirmation = confirmation
            queue.position = actual; revision &+= 1; stallSeconds = 0; save()
            let snapshot = publish(confirmation: confirmation)!
            PlaybackSeekDiagnostics.shared.record("media-confirmed", request: request, actual: actual, resource: resource, revision: revision)
            return PlaybackSeekResult(confirmation: confirmation, snapshot: snapshot)
        } catch {
            if epoch == generation, seekOperation == request.id {
                cancelSeek(); publish()
                PlaybackSeekDiagnostics.shared.record(error is CancellationError ? "media-cancelled" : "media-failed",
                                                      request: request, actual: position, resource: resource)
            }
            throw error
        }
    }
    private func cancelSeek() {
        guard seekOperation != nil || seekWaiter != nil else { return }
        seekOperation = nil; pendingSeekRequest = nil
        seekWaiter?.finish(.failure(CancellationError())); seekWaiter = nil
        player.currentItem?.cancelPendingSeeks()
    }
    func skipNext() async throws {
        if isListeningTogether { try await skipRoom(forward: true) }
        else { try await advance(forward: true, automatic: false) }
    }
    func skipPrevious() async throws {
        if isListeningTogether { try await skipRoom(forward: false); return }
        if position > 3 { try await seek(to: 0) } else { try await advance(forward: false, automatic: false) }
    }
    func play(item: MusicCatalogItem, context: MusicResourceID?, position: Int?) async throws {
        if isListeningTogether { try await recommendRoomSong(item, playNow: true); return }
        guard selected, item.service == .netease, let resource = context ?? item.resource else { throw CancellationError() }
        let epoch = generation, accountToken = session.currentState.contextID
        let songs = try await catalog.allSongs(resource)
        guard selected, !isListeningTogether, epoch == generation, accountToken == session.currentState.contextID else { throw CancellationError() }
        let entries = songs.map { NetEaseQueueEntry(item: $0) }
        let index = position ?? (item.kind == .track ? songs.firstIndex { $0.spotifyID == item.spotifyID } ?? 0 : 0)
        guard entries.indices.contains(index) else { throw NetEaseError.unavailable }
        leaveRadioForNewSelection()
        queue.entries = entries; queue.currentID = entries[index].id; queue.position = 0
        rebuildShuffleOrder()
        try await loadCurrent(position: 0, resetRetries: true)
    }
    func playShuffled(_ item: MusicCatalogItem) async throws {
        guard !isListeningTogether else { throw NetEaseRoomError.controlsUnavailable }
        guard selected, item.service == .netease, let resource = item.resource else { throw CancellationError() }
        let epoch = generation, context = session.currentState.contextID
        let songs = try await catalog.allSongs(resource)
        guard selected, !isListeningTogether, epoch == generation, context == session.currentState.contextID else { throw CancellationError() }
        guard !songs.isEmpty else { throw NetEaseError.unavailable }
        leaveRadioForNewSelection()
        queue.entries = songs.map { NetEaseQueueEntry(item: $0) }
        queue.shuffle = true; queue.currentID = queue.entries.randomElement()?.id
        rebuildShuffleOrder()
        try await loadCurrent(position: 0, resetRetries: true)
    }
    func setShuffle(_ enabled: Bool) async throws {
        guard !isListeningTogether else { throw NetEaseRoomError.controlsUnavailable }
        guard !isPersonalFM else { throw NetEaseRadioError.modesUnavailable }
        queue.shuffle = enabled; rebuildShuffleOrder(); save(); publish()
    }
    func setRepeat(_ mode: MusicRepeatMode) async throws {
        guard !isListeningTogether else { throw NetEaseRoomError.controlsUnavailable }
        guard !isPersonalFM else { throw NetEaseRadioError.modesUnavailable }
        queue.repeatMode = mode; save(); publish()
    }

    func restorePlaybackModes(shuffle: Bool, repeatMode: MusicRepeatMode) {
        if var ordinary = ordinaryBeforeRoom {
            ordinary.shuffle = shuffle
            ordinary.repeatMode = repeatMode
            ordinaryBeforeRoom = ordinary
            save()
            return
        }
        if var currentRadio = radio {
            currentRadio.ordinary.shuffle = shuffle
            currentRadio.ordinary.repeatMode = repeatMode
            radio = currentRadio
            save()
            return
        }
        queue.shuffle = shuffle
        queue.repeatMode = repeatMode
        rebuildShuffleOrder()
        save()
        publish()
    }
    func enqueue(_ item: MusicCatalogItem, next: Bool) async throws {
        if isListeningTogether { try await recommendRoomSong(item); return }
        guard !isPersonalFM else { throw NetEaseRadioError.modesUnavailable }
        guard item.service == .netease, item.kind == .track else { throw MusicServiceError.unsupportedOperation }
        let entry = NetEaseQueueEntry(item: item)
        if next, let index = queue.entries.firstIndex(where: { $0.id == queue.currentID }) { queue.entries.insert(entry, at: index + 1) }
        else { queue.entries.append(entry) }
        if queue.currentID == nil { queue.currentID = entry.id }
        if queue.shuffle {
            var order = queue.shuffleOrder ?? []
            if next, let index = order.firstIndex(where: { $0 == queue.currentID }) { order.insert(entry.id, at: index + 1) }
            else { order.append(entry.id) }
            queue.shuffleOrder = order
        }
        save(); publish()
    }
    func remove(at offsets: IndexSet) {
        guard canEditPersonalQueue else { return }
        let removing = offsets.filter { queue.entries.indices.contains($0) }
        let currentIndex = queue.entries.firstIndex { $0.id == queue.currentID }
        let removesCurrent = currentIndex.map { removing.contains($0) } ?? false
        if removesCurrent {
            generation = UUID(); cancelSeek(); intentPlaying = false; player.pause(); ArtworkAudio.shared.bind(nil); player.replaceCurrentItem(with: nil)
            itemObservation?.invalidate(); itemObservation = nil; queue.position = 0
            lastSeekConfirmation = nil; resourceGeneration = UUID()
            removeCommands(); MusicAudioSession.releasePlayback()
        }
        for i in removing.sorted(by: >) { queue.entries.remove(at: i) }
        if removesCurrent { queue.currentID = queue.entries.isEmpty ? nil : queue.entries[min(currentIndex ?? 0, queue.entries.count - 1)].id }
        let remaining = Set(queue.entries.map(\.id)); queue.shuffleOrder = queue.shuffleOrder?.filter { remaining.contains($0) }
        save(); publish()
    }
    func removeDisplayed(at offsets: IndexSet) {
        let entries = displayedEntries
        let ids = Set(offsets.compactMap { entries.indices.contains($0) ? entries[$0].id : nil })
        remove(at: IndexSet(queue.entries.indices.filter { ids.contains(queue.entries[$0].id) }))
    }
    func move(from offsets: IndexSet, to target: Int) {
        guard canEditPersonalQueue else { return }
        if queue.shuffle { queue.shuffleOrder?.move(fromOffsets: offsets, toOffset: target) }
        else { queue.entries.move(fromOffsets: offsets, toOffset: target) }
        save(); publish()
    }
    func selectEntry(_ id: UUID) async throws {
        guard !isListeningTogether else { throw NetEaseRoomError.controlsUnavailable }
        guard queue.entries.contains(where: { $0.id == id }), selected else { throw CancellationError() }
        queue.currentID = id
        if isPersonalFM { NetEaseRadioState.trimHistory(&queue) }
        try await loadCurrent(position: 0, resetRetries: true)
    }
    func clearAccount() {
        let old = account; deselect(); queue = .init(); radio = nil; account = nil
        if let old { defaults.removeObject(forKey: "netease.queue.v1." + old) }
        if let old { defaults.removeObject(forKey: "netease.radio.v1." + old) }
        if let old { defaults.removeObject(forKey: "netease.room.v1." + old) }
        if let old, defaults === UserDefaults.standard, let url = Self.queueFileURL(account: old) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    private var position: Double {
        let time = player.currentItem == nil ? queue.position : player.currentTime().seconds
        return time.isFinite ? max(0, time) : queue.position
    }
    private var duration: Double { Double(currentEntry?.item.track?.durationMS ?? 0) / 1000 }
    private func activate() throws {
        try MusicAudioSession.acquirePlayback()
        installCommands()
        nowPlayingSession.becomeActiveIfPossible()
    }
    func startPersonalFM() async throws {
        guard !isListeningTogether else { throw NetEaseRoomError.controlsUnavailable }
        guard selected, session.currentState.connected else { throw NetEaseError.expired }
        if isPersonalFM { try await play(); return }
        guard !isStartingRadio else { return }
        cancelRadioWork()
        let token = radioGeneration, context = session.currentState.contextID
        isStartingRadio = true; radioFailure = nil
        defer { if token == radioGeneration { isStartingRadio = false } }
        do {
            let songs = try await catalog.personalFMBatch()
            guard token == radioGeneration, selected, context == session.currentState.contextID else { throw CancellationError() }
            var candidate = NetEaseQueueState()
            var record = NetEaseRadioState(ordinary: queue, radio: candidate)
            guard record.append(songs, to: &candidate) > 0 else { throw NetEaseRadioError.noRecommendations }
            var prepared: NetEaseAudioSource?
            for entry in candidate.entries.prefix(5) {
                do {
                    prepared = try await catalog.audio(entry.item.spotifyID, quality: quality)
                    candidate.currentID = entry.id; break
                } catch let error as NetEaseError where [.unavailable, .restricted, .trialOnly].contains(error) { continue }
            }
            guard token == radioGeneration, selected, context == session.currentState.contextID else { throw CancellationError() }
            guard let prepared else { throw NetEaseRadioError.unavailableBatch }
            // Capture the ordinary position at the actual handoff, not before the request.
            record.ordinary = queue
            record.ordinary.position = position
            save(); radio = record; queue = candidate
            try await loadCurrent(position: 0, resetRetries: true, preparedSource: prepared)
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard token == radioGeneration else { throw CancellationError() }
            radioFailure = error.localizedDescription; throw error
        }
    }

    func exitPersonalFM() {
        guard let record = radio else { cancelRadioWork(); return }
        cancelRadioWork(); generation = UUID(); cancelSeek(); intentPlaying = false; player.pause()
        ArtworkAudio.shared.bind(nil); player.replaceCurrentItem(with: nil); itemObservation?.invalidate(); itemObservation = nil
        removeCommands(); MusicAudioSession.releasePlayback()
        queue = record.ordinary; radio = nil; radioFailure = nil; failure = nil; actualQuality = ""
        lastSeekConfirmation = nil; resourceGeneration = UUID(); revision &+= 1
        if let account { defaults.removeObject(forKey: "netease.radio.v1." + account) }
        save(); publish()
    }
    private func leaveRadioForNewSelection() {
        cancelRadioWork()
        if let record = radio {
            queue.shuffle = record.ordinary.shuffle; queue.repeatMode = record.ordinary.repeatMode
        }
        radio = nil; radioFailure = nil
        if let account { defaults.removeObject(forKey: "netease.radio.v1." + account) }
    }
    private func cancelRadioWork() {
        radioGeneration = UUID(); radioTask?.cancel(); radioTask = nil
        isStartingRadio = false; isRefillingRadio = false
    }
    private func scheduleRadioRefill() {
        guard isPersonalFM, selected, intentPlaying, NetEaseRadioState.pendingCount(queue) <= 2,
              radioTask == nil, radioFailure == nil else { return }
        _ = makeRadioRefillTask()
    }
    private func makeRadioRefillTask() -> Task<Void, Never> {
        if let radioTask { return radioTask }
        let token = radioGeneration
        let work = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refillRadio(expected: token)
        }
        radioTask = work
        return work
    }
    func retryPersonalFM() async {
        guard isPersonalFM, selected else { return }
        radioFailure = nil
        // An explicit retry is allowed while paused; it never starts audio by itself.
        await makeRadioRefillTask().value
    }
    private func refillRadio(expected token: UUID) async {
        guard token == radioGeneration, !Task.isCancelled, isPersonalFM, selected, !isRefillingRadio else { return }
        let context = session.currentState.contextID
        isRefillingRadio = true
        defer { if token == radioGeneration { isRefillingRadio = false; radioTask = nil } }
        for attempt in 0..<3 {
            do {
                try Task.checkCancellation()
                if attempt > 0 { try await Task.sleep(for: .seconds(Double(attempt))) }
                let songs = try await catalog.personalFMBatch()
                try Task.checkCancellation()
                guard selected, token == radioGeneration, context == session.currentState.contextID, var record = radio else { return }
                let count = record.append(songs, to: &queue)
                radio = record
                if count > 0 { radioFailure = nil; save(); return }
                if attempt == 2 { radioFailure = NetEaseRadioError.noRecommendations.localizedDescription }
            } catch is CancellationError { return }
            catch {
                guard token == radioGeneration else { return }
                // Do not retry authentication or server throttling failures.
                if let error = error as? NetEaseError, error == .expired || error == .rateLimited {
                    radioFailure = error.localizedDescription; return
                }
                if attempt == 2 { radioFailure = error.localizedDescription }
            }
        }
    }
    private func advanceRadio(forward: Bool) async throws {
        guard selected, isPersonalFM else { throw MusicServiceError.noPlayback }
        let token = radioGeneration
        for _ in 0..<5 {
            guard token == radioGeneration, let index = queue.entries.firstIndex(where: { $0.id == queue.currentID }) else { throw CancellationError() }
            let expectedEntry = queue.currentID
            if forward && index + 1 >= queue.entries.count {
                if radioFailure == nil { await makeRadioRefillTask().value }
                guard token == radioGeneration else { throw CancellationError() }
            }
            guard queue.currentID == expectedEntry else { throw CancellationError() }
            let target = forward ? index + 1 : index - 1
            guard queue.entries.indices.contains(target) else {
                if !forward { try await seek(to: 0); return }
                try await pause(); radioFailure = radioFailure ?? NetEaseRadioError.noRecommendations.localizedDescription
                throw NetEaseRadioError.noRecommendations
            }
            queue.currentID = queue.entries[target].id
            NetEaseRadioState.trimHistory(&queue)
            do { try await loadCurrent(position: 0, resetRetries: true); return }
            catch let error as NetEaseError where [.unavailable, .restricted, .trialOnly].contains(error) { continue }
        }
        try await pause(); radioFailure = NetEaseRadioError.unavailableBatch.localizedDescription
        throw NetEaseRadioError.unavailableBatch
    }
    private func loadCurrent(position requested: Double, resetRetries: Bool, preparedSource: NetEaseAudioSource? = nil,
                             autoplay: Bool = true) async throws {
        guard selected, let entry = currentEntry else { throw MusicServiceError.noPlayback }
        generation = UUID(); cancelSeek(); let epoch = generation; let context = session.currentState.contextID
        intentPlaying = false; player.pause(); ArtworkAudio.shared.bind(nil); player.replaceCurrentItem(with: nil)
        if resetRetries { reloads = 0 }
        queue.position = requested; actualQuality = ""; failure = nil; stallSeconds = 0; publish()
        do {
            let source: NetEaseAudioSource
            if let preparedSource { source = preparedSource }
            else { source = try await catalog.audio(entry.item.spotifyID, quality: quality) }
            guard selected, generation == epoch, context == session.currentState.contextID else { throw CancellationError() }
            try activate()
            // No account cookie is attached to the independently returned CDN URL.
            let item = makeItem(source.url)
            resourceGeneration = UUID(); lastSeekConfirmation = nil
            PlaybackSeekDiagnostics.shared.record("media-installed", resource: resourceGeneration,
                                                  codec: ["flac", "mp3", "m4a", "aac"].contains(source.url.pathExtension.lowercased())
                                                    ? source.url.pathExtension.lowercased() : "unknown")
            itemObservation?.invalidate()
            player.replaceCurrentItem(with: item)
            ArtworkAudio.shared.bind(item)
            itemObservation = item.observe(\.status, options: [.new]) { @Sendable [weak self, weak item] _, _ in
                Task { @MainActor in
                    guard let self, let item, self.selected, self.intentPlaying, self.player.currentItem === item else { return }
                    if item.status == .failed {
                        if self.reloads < 1 {
                            self.reloads += 1
                            do {
                                if self.isListeningTogether { await self.synchronizeRoom() }
                                else { try await self.loadCurrent(position: self.position, resetRetries: false) }
                            }
                            catch is CancellationError {} catch { self.fail(error) }
                        } else { self.fail(NetEaseError.unavailable) }
                    }
                }
            }
            actualQuality = source.level.isEmpty ? String(localized: "音质未知") : (NetEaseQuality(rawValue: source.level)?.title ?? source.level)
            if !source.level.isEmpty, source.level != quality.rawValue {
                actualQuality += String(localized: "（请求\(quality.title)，服务返回较低或不同音质）")
            }
            if requested > 0 {
                let waiter = NativeSeekAwaiter(); seekWaiter = waiter
                let finished = try await waiter.wait(seconds: seekTimeout) {
                    player.seek(to: CMTime(seconds: requested, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                        Task { @MainActor in waiter.finish(.success(finished)) }
                    }
                }
                seekWaiter = nil
                guard finished else { throw CancellationError() }
            }
            guard selected, generation == epoch else { throw CancellationError() }
            revision &+= 1; intentPlaying = autoplay
            if autoplay { player.play() }
            save(); publish(); scheduleRadioRefill()
        } catch is CancellationError { throw CancellationError() }
        catch { guard generation == epoch else { throw CancellationError() }; cancelSeek(); fail(error); throw error }
    }
    private func advance(forward: Bool, automatic: Bool) async throws {
        if isPersonalFM { try await advanceRadio(forward: forward); return }
        guard selected, let index = queue.entries.firstIndex(where: { $0.id == queue.currentID }) else { throw MusicServiceError.noPlayback }
        let sourceEpoch = generation
        let entries = queue.entries
        if automatic, queue.repeatMode == .one { try await loadCurrent(position: 0, resetRetries: true); return }
        var indices: [Int]
        if queue.shuffle {
            let order = queue.shuffleOrder ?? entries.map(\.id)
            let current = order.firstIndex(of: entries[index].id) ?? 0
            var ids = forward ? Array(order.dropFirst(current + 1)) : Array(order.prefix(current).reversed())
            if queue.repeatMode == .all {
                ids += forward ? Array(order.prefix(current + 1)) : Array(order.dropFirst(current).reversed())
            }
            indices = ids.compactMap { id in entries.firstIndex { $0.id == id } }
        } else if forward {
            indices = Array(entries.indices.dropFirst(index + 1))
            if queue.repeatMode == .all { indices += Array(entries.indices.prefix(index + 1)) }
        } else {
            indices = Array(entries.indices.prefix(index).reversed())
            if queue.repeatMode == .all { indices += Array(entries.indices.dropFirst(index).reversed()) }
        }
        var expectedEpoch = sourceEpoch
        for i in indices {
            try Task.checkCancellation()
            guard selected, generation == expectedEpoch, queue.entries.contains(where: { $0.id == entries[i].id }) else { throw CancellationError() }
            queue.currentID = entries[i].id
            do { try await loadCurrent(position: 0, resetRetries: true); return }
            catch is CancellationError { throw CancellationError() }
            catch {
                if !automatic { throw error }
                guard let reason = error as? NetEaseError, [.unavailable, .restricted, .trialOnly].contains(reason) else { throw error }
                expectedEpoch = generation
            }
        }
        queue.currentID = entries[index].id
        try await pause()
        if automatic, !indices.isEmpty { failure = String(localized: "队列中没有可播放的歌曲。") }
        publish()
    }
    private func rebuildShuffleOrder() {
        guard queue.shuffle else { queue.shuffleOrder = nil; return }
        let rest = queue.entries.map(\.id).filter { $0 != queue.currentID }.shuffled()
        queue.shuffleOrder = queue.currentID.map { [$0] + rest } ?? rest
    }
    private func fail(_ error: Error) {
        intentPlaying = false; player.pause(); failure = error.localizedDescription; save(); publish()
    }
    private func save() {
        guard let account else { return }
        var state = ordinaryBeforeRoom ?? queue
        if ordinaryBeforeRoom == nil { state.position = position }
        if var radio {
            radio.radio = state
            self.radio = radio
            if let data = try? JSONEncoder().encode(radio) { defaults.set(data, forKey: "netease.radio.v1." + account) }
            return
        }
        if defaults === UserDefaults.standard, let url = Self.queueFileURL(account: account) {
            let legacyKey = "netease.queue.v1." + account
            let snapshotState = state
            queueSaveTask?.cancel()
            queueSaveTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshotState) else { return }
                var dir = url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? dir.setResourceValues(values)
                try? data.write(to: url, options: .atomic)
                await MainActor.run { [weak self] in
                    self?.defaults.removeObject(forKey: legacyKey)
                }
            }
            return
        }
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: "netease.queue.v1." + account) }
    }

    private nonisolated static func queueFileURL(account: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let sanitized = account.replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("NetEaseQueue", isDirectory: true)
            .appendingPathComponent("\(sanitized).json")
    }
    @discardableResult
    private func publish(seekAnchor: Double? = nil, confirmation: PlaybackSeekConfirmation? = nil, forceNowPlaying: Bool = false) -> PlaybackSnapshot? {
        // The 250ms sampler can run while AVFoundation is still seeking.
        // Never expose its temporary times as ordinary playback corrections.
        guard seekOperation == nil || seekAnchor != nil else { return nil }
        let position = confirmation?.position ?? seekAnchor ?? self.position
        let e = currentEntry?.item
        let item = e.map { v in PlaybackItem(id: v.spotifyID, uri: v.uri ?? "", title: v.name,
                                            artists: v.track?.artists.map(\.name) ?? [], albumTitle: v.track?.album?.name,
                                            artworkURL: v.artworkURL, duration: duration, isEpisode: false, isAdvertisement: false,
                                            service: .netease, catalogID: v.spotifyID) }
        let playing = seekOperation == nil && intentPlaying && player.timeControlStatus == .playing
        let sampledAt = confirmation?.sampledAt ?? ProcessInfo.processInfo.systemUptime
        var snapshot = PlaybackSnapshot(item: item, isPlaying: playing, position: position, duration: duration,
                                        device: nil, restrictions: roomRestrictions, source: .nativeAudio,
                                        sampledAtUptime: sampledAt, playbackRate: playing ? 1 : 0,
                                        positionRevision: revision, shuffleEnabled: queue.shuffle, repeatMode: queue.repeatMode)
        snapshot.seekConfirmation = lastSeekConfirmation
        snapshot.seekRequest = pendingSeekRequest
        latestSnapshot = snapshot
        continuation.yield(snapshot)
        if selected, MusicAudioSession.ownsPlayback, let item {
            syncRemoteCommandStates(restrictions: snapshot.restrictions, playing: playing)
            updateArtwork(item.artworkURL)
            updateAnimatedArtwork(for: item)
            let signature = NowPlayingSyncSignature(
                trackURI: item.uri,
                title: item.title,
                artist: item.artistLine,
                album: item.albumTitle ?? "",
                duration: duration,
                isPlaying: playing,
                playbackRate: playing ? 1.0 : 0.0,
                positionRevision: revision,
                staticArtworkURL: item.artworkURL,
                hasStaticArtwork: nowArtwork != nil,
                animated1x1ID: animatedArtworkSet?.square?.artworkID,
                animated3x4ID: animatedArtworkSet?.tall?.artworkID
            )
            if NowPlayingSyncSignature.shouldPublish(
                previous: lastNowPlayingSignature,
                next: signature,
                previousPosition: lastNowPlayingPosition,
                previousUptime: lastNowPlayingUptime,
                currentPosition: position,
                currentUptime: sampledAt,
                force: forceNowPlaying || confirmation != nil
            ) {
                var info: [String: Any] = [
                    MPMediaItemPropertyTitle: item.title,
                    MPMediaItemPropertyArtist: item.artistLine,
                    MPMediaItemPropertyAlbumTitle: item.albumTitle ?? "",
                    MPMediaItemPropertyPlaybackDuration: duration,
                    MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
                    MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
                    MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
                    MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
                    MPNowPlayingInfoPropertyExternalContentIdentifier: item.uri,
                ]
                if let nowArtwork { info[MPMediaItemPropertyArtwork] = nowArtwork }
                if #available(iOS 26.0, *) {
                    if let animated1x1 = cachedAnimated1x1 {
                        info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = animated1x1
                    }
                    if let animated3x4 = cachedAnimated3x4 {
                        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = animated3x4
                    }
                }
                let center = nowPlayingSession.nowPlayingInfoCenter
                center.nowPlayingInfo = info
                center.playbackState = playing ? .playing : .paused
                lastNowPlayingSignature = signature
                lastNowPlayingPosition = position
                lastNowPlayingUptime = sampledAt
            }
        }
        return snapshot
    }
    private func syncRemoteCommandStates(restrictions: PlaybackRestrictions, playing: Bool) {
        if let last = lastCommandState, last.0 == restrictions, last.1 == playing { return }
        lastCommandState = (restrictions, playing)
        let center = nowPlayingSession.remoteCommandCenter
        center.playCommand.isEnabled = restrictions.canResume
        center.pauseCommand.isEnabled = restrictions.canPause
        center.togglePlayPauseCommand.isEnabled = playing ? restrictions.canPause : restrictions.canResume
        center.changePlaybackPositionCommand.isEnabled = restrictions.canSeek
        center.nextTrackCommand.isEnabled = restrictions.canSkipNext
        center.previousTrackCommand.isEnabled = restrictions.canSkipPrevious
    }
    private func updateArtwork(_ url: URL?) {
        guard artworkURL != url else { return }
        artworkTask?.cancel(); artworkURL = url; nowArtwork = nil
        guard let url, let trusted = NetEaseDecoder.image(url.absoluteString) else { return }
        let entry = queue.currentID
        artworkTask = Task { [weak self] in
            guard let data = try? await ArtworkImageData.load(trusted), data.count <= 8 * 1024 * 1024,
                  !Task.isCancelled else { return }
            let image = await Task.detached(priority: .utility) { UIImage(data: data) }.value
            guard !Task.isCancelled, let image, let self,
                  selected, queue.currentID == entry, artworkURL == url else { return }
            nowArtwork = NetEaseNowPlayingArtwork.make(image)
            publish(forceNowPlaying: true)
        }
    }
    private func updateAnimatedArtwork(for item: PlaybackItem) {
        guard #available(iOS 26.0, *) else { return }
        guard animatedArtworkTrackURI != item.uri else { return }
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackURI = item.uri
        clearAnimatedArtworkObjects()
        guard let resolver = animatedArtworkResolver else { return }
        let entry = queue.currentID
        let targetURI = item.uri
        animatedArtworkTask = Task { [weak self] in
            let resolved = await resolver(item)
            guard !Task.isCancelled, let self,
                  self.selected, self.queue.currentID == entry,
                  self.animatedArtworkTrackURI == targetURI else { return }
            self.applyAnimatedArtworkSet(resolved)
            if resolved != nil {
                self.publish(forceNowPlaying: true)
            }
        }
    }
    private func applyAnimatedArtworkSet(_ set: LockScreenAnimatedArtworkSet?) {
        animatedArtworkSet = set
        if #available(iOS 26.0, *) {
            if let square = set?.square {
                if cachedAnimated1x1ID != square.artworkID {
                    cachedAnimated1x1ID = square.artworkID
                    cachedAnimated1x1 = NetEaseNowPlayingArtwork.makeAnimated(square)
                }
            } else {
                cachedAnimated1x1ID = nil
                cachedAnimated1x1 = nil
            }
            if let tall = set?.tall {
                if cachedAnimated3x4ID != tall.artworkID {
                    cachedAnimated3x4ID = tall.artworkID
                    cachedAnimated3x4 = NetEaseNowPlayingArtwork.makeAnimated(tall)
                }
            } else {
                cachedAnimated3x4ID = nil
                cachedAnimated3x4 = nil
            }
        }
    }
    private func clearAnimatedArtworkObjects() {
        animatedArtworkSet = nil
        cachedAnimated1x1ID = nil
        cachedAnimated1x1 = nil
        cachedAnimated3x4ID = nil
        cachedAnimated3x4 = nil
    }
    private func clearAnimatedArtworkState() {
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackURI = nil
        clearAnimatedArtworkObjects()
    }
    private func installCommands() {
        guard commands.isEmpty else { return }
        let center = nowPlayingSession.remoteCommandCenter
        func command(_ c: MPRemoteCommand, _ action: @escaping @MainActor () async throws -> Void) {
            let target = c.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, self.selected else { return }
                    do { try await action() } catch is CancellationError {}
                    catch { if self.isListeningTogether { self.roomNotice = error.localizedDescription } else { self.fail(error) } }
                }
                return .success
            }
            commands.append((c, target))
        }
        command(center.playCommand) { [weak self] in try await self?.play() }
        command(center.pauseCommand) { [weak self] in try await self?.pause() }
        command(center.nextTrackCommand) { [weak self] in try await self?.skipNext() }
        command(center.previousTrackCommand) { [weak self] in try await self?.skipPrevious() }
        command(center.togglePlayPauseCommand) { [weak self] in
            guard let self else { return }; if intentPlaying { try await pause() } else { try await play() }
        }
        let target = center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor in
                guard let self, self.selected else { return }
                do { try await self.seek(to: time) } catch is CancellationError {}
                catch { if self.isListeningTogether { self.roomNotice = error.localizedDescription } else { self.fail(error) } }
            }
            return .success
        }
        commands.append((center.changePlaybackPositionCommand, target))
    }
    private func removeCommands() {
        commands.forEach { command, target in
            command.removeTarget(target)
            command.isEnabled = true
        }
        commands.removeAll()
        lastCommandState = nil
        lastNowPlayingSignature = nil
        if MusicAudioSession.ownsPlayback {
            nowPlayingSession.nowPlayingInfoCenter.nowPlayingInfo = nil
            nowPlayingSession.nowPlayingInfoCenter.playbackState = .stopped
        }
    }
    /// Invalidates pending source/seek work as well as pausing ready audio.
    func suspendForInterruption() {
        guard selected else { return }
        resumeAfterInterruption = false
        if isListeningTogether { roomPausedLocally = true }
        cancelRadioWork()
        PlaybackSeekDiagnostics.shared.record("media-interrupted")
        generation = UUID(); cancelSeek(); intentPlaying = false; player.pause()
        queue.position = position
        // Stop republishing our metadata over another app after a system interruption.
        removeCommands(); MusicAudioSession.releasePlayback(); save(); publish()
    }

    func handleAudioSessionInterruption(type: UInt?, options: UInt?) {
        guard selected else { return }
        if type == AVAudioSession.InterruptionType.began.rawValue {
            resumeAfterInterruption = intentPlaying && !isListeningTogether
            cancelRadioWork()
            PlaybackSeekDiagnostics.shared.record("media-interrupted")
            generation = UUID(); cancelSeek(); intentPlaying = false; player.pause()
            queue.position = position
            save(); publish()
        } else if type == AVAudioSession.InterruptionType.ended.rawValue {
            let shouldResume = resumeAfterInterruption
            resumeAfterInterruption = false
            let interruptionOptions = AVAudioSession.InterruptionOptions(rawValue: options ?? 0)
            if shouldResume, interruptionOptions.contains(.shouldResume) {
                Task { @MainActor [weak self] in
                    try? await self?.play()
                }
            }
        }
    }
    private func resetAudioServices() {
        guard selected else { return }
        suspendForInterruption()
        player = AVPlayer()
        let npSession = MPNowPlayingSession(players: [player])
        npSession.automaticallyPublishesNowPlayingInfo = false
        nowPlayingSession = npSession
        itemObservation?.invalidate(); itemObservation = nil
        lastSeekConfirmation = nil; resourceGeneration = UUID()
        removeCommands(); MusicAudioSession.releasePlayback(); publish()
    }
    private func installNotifications() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let finishedID = (notification.object as? AVPlayerItem).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, self.selected, let current = self.player.currentItem, finishedID == ObjectIdentifier(current) else { return }
                let epoch = self.generation
                Task { @MainActor in
                    guard self.selected, self.generation == epoch else { return }
                    if let room = self.listeningRoom {
                        if room.kind == .duet, room.isHost { try? await self.skipRoom(forward: true) }
                        else { self.intentPlaying = false; self.publish() }
                        return
                    }
                    do { try await self.advance(forward: true, automatic: true) }
                    catch is CancellationError {} catch { self.fail(error) }
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleAudioSessionInterruption(type: type, options: options)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.suspendForInterruption() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetAudioServices() }
        })
    }
}

extension NetEasePlayback {
    private var roomRestrictions: PlaybackRestrictions {
        guard let room = listeningRoom else { return .unrestricted }
        let track = room.clock?.track
        let ordered = room.tracks
        let index = ordered.firstIndex { $0.id == track?.id }
        let next = room.kind == .group ? track?.businessID != nil :
            index.map { $0 + 1 < ordered.count } ?? !ordered.isEmpty
        return .init(canPause: track != nil, canResume: track != nil,
                     canSeek: room.kind == .duet && (bridge.external ? track != nil : track?.id == currentEntry?.item.spotifyID && player.currentItem != nil),
                     canSkipNext: next, canSkipPrevious: room.kind == .duet && (index ?? 0) > 0)
    }

    var roomShareLink: NetEaseRoomInvite? {
        guard let room = listeningRoom, let inviter = session.profile?.id else { return nil }
        return .init(kind: room.kind, room: room.id, inviter: inviter,
                     song: room.clock?.track.id ?? currentEntry?.item.spotifyID ?? ordinaryBeforeRoom?.entries.first?.item.spotifyID)
    }

    var duetChatPeer: NetEaseRoomMember? {
        guard let viewer = session.profile?.id else { return nil }
        return listeningRoom?.chattingPeer(viewer: viewer)
    }

    func createRoom(_ kind: NetEaseRoomKind) async throws {
        try await withRoomOperation {
            if try await self.recoverRoom() { return }
            try await self.startNewRoom(kind)
            self.roomActivity.status(String(localized: "已创建\(kind.title)"), symbol: "checkmark.circle")
        }
        await synchronizeRoom()
    }

    private func startNewRoom(_ kind: NetEaseRoomKind) async throws {
        let track: String?
        if bridge.external {
            try await bridge.capture()
            track = try await bridge.hostSong().spotifyID
        } else { track = currentEntry?.item.spotifyID }
        if kind == .group, !bridge.external {
            guard let track else { throw NetEaseRoomError.selectSong }
            _ = try await catalog.audio(track, quality: quality)
        }
        try checkRoomContext()
        var room = try await roomAPI.create(kind, track: track)
        try checkRoomContext()
        room.isHost = true
        enterRoom(room)
        if kind == .duet, let track {
            let queue = bridge.external ? [] : ordinaryBeforeRoom?.entries.map(\.item.spotifyID) ?? []
            let ids = queue.contains(track) ? Array(queue.prefix(300)) : [track]
            try await roomAPI.replaceDuetQueue(room, ids: ids.contains(track) ? ids : [track],
                                               version: nextRoomSequence())
            try await sendDuetCommand(room, "GOTO", song: track,
                                      playing: bridge.external ? bridge.playing : true,
                                      position: bridge.external ? bridge.position : 0)
        }
        if bridge.external { importPending(room) }
    }

    enum FriendRoomAction {
        case openRoom, sent(NetEaseRoomInvite), needsConfirmation(NetEaseListeningRoom), deliveryUnknown(NetEaseRoomInvite)
    }

    func listenWithFriend(_ peer: NetEaseRoomMember, replacing expected: NetEaseListeningRoom? = nil) async throws -> FriendRoomAction {
        let result: FriendRoomAction = try await withRoomOperation {
            guard let viewer = session.profile?.id, NetEaseRoomInvite.numericID(peer.id) != nil, peer.id != viewer else {
                throw NetEaseMessageError.invalidRecipient
            }
            if listeningRoom == nil { _ = try await recoverRoom() }
            if let room = listeningRoom {
                if room.chattingPeer(viewer: viewer)?.id == peer.id { return .openRoom }
                let isEmptyDuet = room.kind == .duet && room.isHost && room.members.allSatisfy { $0.id == viewer }
                if !isEmptyDuet {
                    guard expected?.id == room.id, expected?.kind == room.kind else { return .needsConfirmation(room) }
                    try await roomAPI.leave(room)
                    try checkRoomContext()
                    restoreOrdinaryPlayback(forgetRoom: true)
                }
            }
            if listeningRoom == nil { try await startNewRoom(.duet) }
            guard let invite = roomShareLink else { throw NetEaseRoomError.roomChanged }
            try checkRoomContext()
            do {
                try await roomAPI.sendInvite(invite, to: peer)
            } catch where NetEaseMessageError.mayHaveDelivered(error) {
                return .deliveryUnknown(invite)
            }
            return .sent(invite)
        }
        await synchronizeRoom()
        return result
    }

    func joinRoom(_ invite: NetEaseRoomInvite, replacing: Bool) async throws {
        try await withRoomOperation {
            _ = try await self.recoverRoom()
            if let room = self.listeningRoom {
                if room.kind == invite.kind, room.id == invite.room { return }
                guard replacing else { throw NetEaseRoomError.roomChanged }
                try await self.roomAPI.leave(room)
                try self.checkRoomContext()
                self.restoreOrdinaryPlayback(forgetRoom: true)
            }
            if bridge.external { try await bridge.capture(); try checkRoomContext() }
            let joined = try await self.roomAPI.join(invite)
            try self.checkRoomContext()
            self.enterRoom(joined)
            self.roomActivity.status(String(localized: "已加入\(joined.kind.title)"), symbol: "checkmark.circle")
        }
        await synchronizeRoom()
    }

    func refreshListeningRoom() async throws {
        if listeningRoom == nil { _ = try await withRoomOperation { try await self.recoverRoom() } }
        await synchronizeRoom()
    }

    func leaveRoom() async throws {
        try await withRoomOperation {
            guard let room = self.listeningRoom else { return }
            do { try await self.roomAPI.leave(room) }
            catch NetEaseError.request(488) {}
            try self.checkRoomContext()
            self.restoreOrdinaryPlayback(forgetRoom: true)
            self.roomActivity.end(text: String(localized: "你已离开房间"))
        }
    }

    private func enterRoom(_ room: NetEaseListeningRoom) {
        var backup = radio?.ordinary ?? queue
        if radio == nil { backup.position = position }
        ordinaryBeforeRoom = backup
        leaveRadioForNewSelection()
        clearRoomAudio()
        queue = .init()
        listeningRoom = room
        bridge.model?.refreshBackgroundLyricsRuntime()
        if let account { roomActivity.begin(room, account: account) }
        roomPausedLocally = false
        if let account { defaults.set(room.kind.rawValue, forKey: "netease.room.v1." + account) }
        save()
        publish()
        scheduleRoomPolling()
    }

    private func restoreOrdinaryPlayback(forgetRoom: Bool) {
        roomImport?.cancel()
        roomImport = nil
        audit = RoomQueueAudit()
        lastSyncedRoomTrackID = nil
        lastNotifiedRemovals = nil
        bridge.finish()
        roomPolling?.cancel()
        roomPolling = nil
        roomSync?.cancel()
        roomSync = nil
        roomMessageRead?.cancel()
        roomMessageRead = nil
        roomMessageReadID = UUID()
        lastRoomMessageRead = -.infinity
        roomActivity.reset()
        clearRoomAudio()
        queue = ordinaryBeforeRoom ?? .init()
        ordinaryBeforeRoom = nil
        listeningRoom = nil
        bridge.model?.refreshBackgroundLyricsRuntime()
        roomQueue = []
        externalRoomTrack = nil
        roomPausedLocally = false
        unavailableRoomTrack = nil
        if forgetRoom, let account { defaults.removeObject(forKey: "netease.room.v1." + account) }
        save()
        publish()
    }

    private func clearRoomAudio() {
        guard !bridge.external else { return }
        generation = UUID()
        cancelSeek()
        intentPlaying = false
        player.pause()
        ArtworkAudio.shared.bind(nil); player.replaceCurrentItem(with: nil)
        itemObservation?.invalidate()
        itemObservation = nil
        lastSeekConfirmation = nil
        actualQuality = ""
        failure = nil
        resourceGeneration = UUID()
        revision &+= 1
        removeCommands()
        MusicAudioSession.releasePlayback()
    }

    private func pauseRoomLocally() {
        roomPausedLocally = true
        generation = UUID()
        cancelSeek()
        intentPlaying = false
        player.pause()
        queue.position = position
        publish()
    }

    private func cancelRoomWork() {
        roomGeneration = UUID()
        roomPolling?.cancel()
        roomPolling = nil
        roomSync?.cancel()
        roomSync = nil
        roomSyncID = UUID()
        roomBusy = false
        roomNotice = nil
    }

    func resumeStoredRoomIfNeeded() {
        guard listeningRoom == nil, session.currentState.connected else { return }
        accountChanged()
        if let model = bridge.model, !bridge.approved(model.selectedMusicService) { return }
        resumeStoredRoom()
    }

    func handleExternalPermissionChanged() {
        guard bridge.external, let roomID = listeningRoom?.id, let source = bridge.model?.selectedMusicService else { return }
        if !bridge.approved(source) {
            roomImport?.cancel()
            roomSync?.cancel()
            bridge.invalidate()
            roomNotice = RoomPlaybackIssue.permission.localizedDescription
        }
        Task { @MainActor [weak self] in
            guard let self, listeningRoom?.id == roomID, bridge.model?.selectedMusicService == source else { return }
            if !bridge.approved(source) {
                do { try await bridge.pause() } catch { roomNotice = error.localizedDescription }
            } else {
                if let roomSync { await roomSync.value }
                await synchronizeRoom()
            }
        }
    }

    private func resumeStoredRoom() {
        guard let account, defaults.string(forKey: "netease.room.v1." + account) != nil else { return }
        scheduleRoomPolling()
    }

    private func recoverRoom() async throws -> Bool {
        if listeningRoom != nil { return true }
        if let model = bridge.model { try bridge.authorize(model.selectedMusicService) }
        let preferred = account.flatMap { defaults.string(forKey: "netease.room.v1." + $0) }
            .flatMap(NetEaseRoomKind.init(rawValue:))
        let kinds: [NetEaseRoomKind] = preferred == .group ? [.group, .duet] : [.duet, .group]
        let api = roomAPI
        for kind in kinds {
            if let room = try await api.current(kind) {
                try checkRoomContext()
                if bridge.external { try await bridge.capture(); try checkRoomContext() }
                enterRoom(room)
                return true
            }
            try checkRoomContext()
        }
        if let account { defaults.removeObject(forKey: "netease.room.v1." + account) }
        return false
    }

    private func scheduleRoomPolling() {
        guard roomPolling == nil else { return }
        let token = roomGeneration
        roomPolling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.roomGeneration == token, self.selected || self.bridge.external else { return }
                if self.listeningRoom == nil {
                    do {
                        let recovered = try await self.withRoomOperation { try await self.recoverRoom() }
                        if !recovered {
                            if self.roomGeneration == token { self.roomPolling = nil }
                            return
                        }
                    } catch is CancellationError { return }
                    catch { self.roomNotice = error.localizedDescription }
                }
                await self.synchronizeRoom()
                let wait = self.listeningRoom?.heartbeat ?? 5
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private func synchronizeRoom() async {
        guard !roomBusy, let room = listeningRoom else { return }
        if let roomSync { await roomSync.value; return }
        let token = UUID()
        roomSyncID = token
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if self.roomSyncID == token { self.roomSync = nil } }
            await self.refreshRoomSnapshot(room)
        }
        roomSync = task
        await task.value
    }

    private func refreshRoomSnapshot(_ room: NetEaseListeningRoom) async {
        var receivedRoomSnapshot = false
        do {
            let context = session.currentState.contextID
            var next = try await roomAPI.update(room, position: roomPosition, playing: roomPlaying)
            try checkRoomContext()
            guard listeningRoom?.id == room.id else { throw CancellationError() }
            receivedRoomSnapshot = true
            if let last = room.clock?.version, let version = next.clock?.version, version < last {
                next.clock = room.clock
            }
            next.isHost = room.isHost || next.isHost
            if !next.hasRoster { next.members = room.members }
            if !next.hasQueue { next.tracks = room.tracks }
            listeningRoom = next
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let previousIDs = Set(room.tracks.map(\.id))
            let newlyAddedIDs = next.tracks.map(\.id).filter { !previousIDs.contains($0) && $0 != next.clock?.track.id }
            if bridge.external, !newlyAddedIDs.isEmpty {
                audit.prioritize(newlyAddedIDs)
            }
            if bridge.external, let currentID = next.clock?.track.id, currentID != lastSyncedRoomTrackID {
                audit.resetBlocksForNewTrack()
            }
            roomActivity.observeRoster(next, now: sampledAt)
            readRoomMessages(next, now: sampledAt)
            if bridge.external, let source = bridge.model?.selectedMusicService, !bridge.approved(source) {
                if bridge.playing { try await bridge.pause() }
                roomNotice = RoomPlaybackIssue.permission.localizedDescription
                return
            }
            if !bridge.external { try await applyRoomClock(next.clock) }
            try await refreshRoomMetadata(next)
            guard context == session.currentState.contextID, listeningRoom?.id == next.id else { return }
            let names = roomQueue.reduce(into: [String: String]()) { $0[$1.spotifyID] = $1.name }
            roomActivity.observeQueue(next, now: sampledAt, names: names)
            if bridge.external, audit.blocked.isEmpty {
                try await bridge.sync(next.clock, paused: roomPausedLocally)
                lastSyncedRoomTrackID = next.clock?.track.id
            }
            if bridge.external { try await auditExternalQueue(next) }
            if bridge.external, !audit.blocked.isEmpty { return }
            if bridge.external, roomNotice != nil { roomActivity.status("已恢复一起听同步", symbol: "arrow.triangle.2.circlepath") }
            roomNotice = nil
        } catch is CancellationError {}
        catch NetEaseRoomError.ended {
            guard !Task.isCancelled else { return }
            restoreOrdinaryPlayback(forgetRoom: true)
            roomNotice = NetEaseRoomError.ended.localizedDescription
            roomActivity.end(text: String(localized: "一起听房间已结束"))
        } catch NetEaseError.request(488) {
            guard !Task.isCancelled else { return }
            restoreOrdinaryPlayback(forgetRoom: true)
            roomNotice = NetEaseRoomError.ended.localizedDescription
            roomActivity.end(text: String(localized: "一起听房间已结束"))
        } catch {
            if !Task.isCancelled {
                if !receivedRoomSnapshot { roomActivity.connectionInterrupted() }
                if bridge.external {
                    if bridge.playing { try? await bridge.pause() }
                    if roomNotice != error.localizedDescription {
                        roomActivity.synchronizationPaused(reason: error.localizedDescription)
                    }
                }
                roomNotice = error.localizedDescription
            }
        }
    }

    // Publish room identity even when the external catalogue cannot match the song.
    // These rows are for display only. They never grant playback rights.
    private func refreshRoomMetadata(_ room: NetEaseListeningRoom) async throws {
        let current = bridge.external ? room.clock?.track.id : nil
        let ids = room.tracks.prefix(50).map(\.id)
        if current != externalRoomTrack?.spotifyID { externalRoomTrack = nil }
        if ids == roomQueue.map(\.spotifyID), !roomQueue.contains(where: { $0.track == nil }),
           current == externalRoomTrack?.spotifyID { return }
        var known = [String: MusicCatalogItem]()
        for item in roomQueue where item.track != nil { known[item.spotifyID] = item }
        if let externalRoomTrack { known[externalRoomTrack.spotifyID] = externalRoomTrack }
        var missing = Set(ids)
        if let current { missing.insert(current) }
        missing.subtract(known.keys)
        if !missing.isEmpty {
            let items = try? await catalog.songs(missing.sorted())
            try checkRoomContext()
            guard listeningRoom?.id == room.id else { throw CancellationError() }
            for item in items ?? [] where item.track != nil { known[item.spotifyID] = item }
        }
        externalRoomTrack = current.flatMap { known[$0] }
        roomQueue = ids.map { known[$0] ?? NetEaseDecoder.missingTrack($0) }
    }

    private func readRoomMessages(_ room: NetEaseListeningRoom, now: TimeInterval) {
        guard roomMessageRead == nil, now - lastRoomMessageRead >= 5,
              let account else { return }
        let peer = room.chattingPeer(viewer: account)
        guard room.kind == .group ? room.chatID != nil : room.hasRoster && peer != nil else { return }
        let request = UUID()
        roomMessageReadID = request
        lastRoomMessageRead = now
        let context = session.currentState.contextID
        roomMessageRead = Task { [weak self] in
            guard let self else { return }
            defer { if self.roomMessageReadID == request { self.roomMessageRead = nil } }
            let api = self.roomAPI
            let messages = if let peer { try? await api.duetMessages(room, peer: peer) }
                           else { try? await api.messages(room) }
            guard !Task.isCancelled, let messages, self.roomMessageReadID == request,
                  self.session.currentState.contextID == context,
                  self.listeningRoom?.id == room.id, self.listeningRoom?.kind == room.kind,
                  self.duetChatPeer?.id == peer?.id else { return }
            self.roomActivity.observeMessages(messages, peer: peer?.id, receivedAt: Date())
        }
    }

    private func applyRoomClock(_ clock: NetEaseRoomClock?) async throws {
        guard let clock else {
            if currentEntry != nil { clearRoomAudio(); queue = .init(); publish() }
            return
        }
        let shouldPlay = clock.playing && !roomPausedLocally
        let target = clock.target(at: ProcessInfo.processInfo.systemUptime)
        if currentEntry?.item.spotifyID != clock.track.id || player.currentItem == nil || player.currentItem?.status == .failed {
            guard unavailableRoomTrack != clock.track else { return }
            if currentEntry?.item.spotifyID != clock.track.id {
                clearRoomAudio()
                queue = .init()
                publish()
            }
            do {
                let cached = roomQueue.first { $0.spotifyID == clock.track.id && $0.track != nil }
                let item: MusicCatalogItem?
                if let cached { item = cached }
                else { item = try await catalog.songs([clock.track.id]).first }
                try checkRoomContext()
                guard let item, item.availability != .restricted else { throw NetEaseError.restricted }
                let entry = NetEaseQueueEntry(item: item)
                queue.entries = [entry]; queue.currentID = entry.id
                let corrected = min(max(0, duration - 0.1), clock.target(at: ProcessInfo.processInfo.systemUptime))
                try await loadCurrent(position: duration > 0 ? corrected : target, resetRetries: true, autoplay: shouldPlay)
                unavailableRoomTrack = nil
            } catch let error as NetEaseError where [.restricted, .trialOnly, .unavailable].contains(error) {
                unavailableRoomTrack = clock.track
                fail(error)
                throw error
            }
            return
        }
        let bounded = duration > 0 ? min(target, max(0, duration - 0.1)) : target
        if !shouldPlay { player.pause(); intentPlaying = false }
        if !roomPausedLocally, abs(position - bounded) > (clock.forceSync || !intentPlaying ? 0.25 : 1.0),
           let uri = currentEntry?.item.uri {
            _ = try await seekLocally(.init(id: UUID(), service: .netease, sourceGeneration: generation,
                                            trackURI: uri, target: bounded, entry: .remote,
                                            requestedAt: ProcessInfo.processInfo.systemUptime))
        }
        try checkRoomContext()
        if shouldPlay, !intentPlaying { try activate(); intentPlaying = true; player.play() }
        publish()
    }

    func recommendRoomSong(_ candidate: MusicCatalogItem, announce: Bool = true, playNow: Bool = false) async throws {
        let source = bridge.model?.selectedMusicService ?? .netease
        let roomID = listeningRoom?.id
        let item = bridge.external ? try await bridge.match(candidate, for: source).room : candidate
        guard roomID == listeningRoom?.id, source == (bridge.model?.selectedMusicService ?? .netease) else { throw CancellationError() }
        guard item.service == .netease, item.kind == .track, let id = NetEaseRoomInvite.numericID(item.spotifyID) else {
            throw NetEaseRoomError.controlsUnavailable
        }
        try await sendRoomControl { room in
            let alreadyQueued = room.kind == .duet && room.tracks.contains { $0.id == id }
            if room.kind == .group {
                try await self.roomAPI.groupSong(room, song: .init(id: id, businessID: nil), next: false)
            } else {
                if self.bridge.external {
                    try await self.verifyRoomQueue(room)
                    guard self.bridge.verified(id) else { throw RoomPlaybackIssue.changed }
                }
                if !alreadyQueued {
                    guard room.hasQueue, room.tracks.count < 300 else { throw NetEaseRoomError.controlsUnavailable }
                    let ids = room.tracks.map(\.id) + [id]
                    try await self.roomAPI.replaceDuetQueue(room, ids: ids, version: self.nextRoomSequence())
                    try self.checkRoomContext()
                    if self.bridge.external {
                        let confirmed = try await self.roomAPI.update(room, position: self.roomPosition, playing: self.roomPlaying)
                        try self.checkRoomContext()
                        guard confirmed.hasQueue, confirmed.tracks.map(\.id) == ids,
                              confirmed.clock?.track == room.clock?.track, self.bridge.verified(id) else {
                            throw RoomPlaybackIssue.changed
                        }
                    }
                    self.roomActivity.addedLocally(item, now: ProcessInfo.processInfo.systemUptime, alreadyQueued: false, announce: announce)
                }
                if playNow || room.clock == nil {
                    try self.checkRoomContext()
                    try await self.sendDuetCommand(room, "GOTO", song: id, playing: true, position: 0)
                    self.roomPausedLocally = false
                    self.unavailableRoomTrack = nil
                }
                return
            }
            try self.checkRoomContext()
            self.roomActivity.addedLocally(item, now: ProcessInfo.processInfo.systemUptime, alreadyQueued: alreadyQueued, announce: announce)
        }
    }

    private func verifyRoomQueue(_ room: NetEaseListeningRoom) async throws {
        let fresh = try await roomAPI.update(room, position: roomPosition, playing: roomPlaying)
        try checkRoomContext()
        guard room.hasQueue, fresh.hasQueue, fresh.tracks == room.tracks, fresh.queueRevision == room.queueRevision,
              fresh.clock?.version == room.clock?.version, fresh.clock?.track == room.clock?.track,
              listeningRoom?.id == room.id else { throw RoomPlaybackIssue.changed }
    }

    private struct RoomAuditError: LocalizedError {
        let errorDescription: String?
    }

    static func removalNoticeMessage(titles: [String], reasons: [String]) -> String {
        let joined = titles.prefix(3).map { "《\($0)》" }.joined(separator: "、")
            + (titles.count > 3 ? "等 \(titles.count) 首" : "")
        let reasonText = reasons.first.map { "（\($0)）" } ?? ""
        let raw = "[Lyra 一起听] 已移除 \(titles.count) 首本机无法完整播放的待播歌曲：\(joined)\(reasonText)"
        return String(raw.prefix(480))
    }

    private func auditExternalQueue(_ room: NetEaseListeningRoom) async throws {
        guard let source = bridge.model?.selectedMusicService else { return }
        let deferredSync = !audit.blocked.isEmpty
        let batch = audit.batch(room, limit: 6)
        try checkRoomContext()
        var removableDenied: [String] = []
        var removableReasons: [String] = []
        var firstFailureMessage: String?

        for id in batch {
            do {
                _ = try await bridge.resolveID(id, for: source)
                try checkRoomContext()
                audit.record(id, accepted: true)
            } catch is CancellationError { throw CancellationError() }
            catch {
                try checkRoomContext()
                audit.record(id, accepted: false)
                let title = roomQueue.first { $0.spotifyID == id }?.name ?? id
                if let issue = error as? RoomPlaybackIssue, case .denied = issue,
                   room.kind == .duet, room.isHost {
                    removableDenied.append(id)
                    if !removableReasons.contains(issue.localizedDescription) {
                        removableReasons.append(issue.localizedDescription)
                    }
                    continue
                }
                if bridge.playing { try await bridge.pause() }
                if firstFailureMessage == nil {
                    if let issue = error as? RoomPlaybackIssue, case .denied = issue {
                        firstFailureMessage = "《\(title)》\(issue.localizedDescription) 当前无安全移除权限，已保留房间队列。"
                    } else {
                        firstFailureMessage = "《\(title)》\(error.localizedDescription) 已保留房间队列。"
                    }
                }
            }
        }

        if !removableDenied.isEmpty {
            let fresh = try await roomAPI.update(room, position: roomPosition, playing: roomPlaying)
            try checkRoomContext()
            guard room.queueRevision != nil,
                  let plan = RoomRecording.batchRemoval(Set(removableDenied), room: room, fresh: fresh),
                  listeningRoom?.id == room.id else {
                if bridge.playing { try await bridge.pause() }
                let titles = removableDenied.prefix(2).map { id in
                    "《\(roomQueue.first { $0.spotifyID == id }?.name ?? id)》"
                }.joined(separator: "、")
                throw RoomAuditError(errorDescription: "无法安全移除不可播歌曲 \(titles)（无法核对队列版本或条目），已保留队列。")
            }
            try bridge.authorize(source)
            try await roomAPI.replaceDuetQueue(room, ids: plan.remaining, version: nextRoomSequence())
            try checkRoomContext()
            var confirmed = try await roomAPI.update(room, position: roomPosition, playing: roomPlaying)
            try checkRoomContext()
            guard confirmed.hasQueue, confirmed.tracks.map(\.id) == plan.remaining else {
                throw RoomPlaybackIssue.changed
            }
            confirmed.isHost = room.isHost || confirmed.isHost
            if !confirmed.hasRoster { confirmed.members = room.members }
            listeningRoom = confirmed
            for id in plan.removed {
                audit.record(id, accepted: true)
            }
            let removedTitles = plan.removed.map { id in roomQueue.first { $0.spotifyID == id }?.name ?? id }
            roomActivity.confirmedBatchRemoval(confirmed, titles: removedTitles, reasons: removableReasons)
            let sortedRemoved = plan.removed.sorted()
            if let peer = duetChatPeer,
               lastNotifiedRemovals?.roomID != room.id || lastNotifiedRemovals?.ids != sortedRemoved {
                lastNotifiedRemovals = (room.id, sortedRemoved)
                let notice = Self.removalNoticeMessage(titles: removedTitles, reasons: removableReasons)
                let messaging = NetEaseMessaging(session: session)
                Task { try? await messaging.sendText(notice, to: peer) }
            }
        }

        if let firstFailureMessage {
            throw RoomAuditError(errorDescription: firstFailureMessage)
        }
        if deferredSync, audit.blocked.isEmpty {
            guard let latest = listeningRoom, latest.id == room.id else { throw CancellationError() }
            try await bridge.sync(latest.clock, paused: roomPausedLocally)
            lastSyncedRoomTrackID = latest.clock?.track.id
        }
    }

    private func appendImportedBatch(_ verifiedIDs: [String], roomID: String) async throws -> Int {
        try await withRoomOperation {
            guard let current = self.listeningRoom, current.id == roomID else { throw CancellationError() }
            if current.kind == .group {
                var added = 0
                for id in verifiedIDs {
                    try self.checkRoomContext()
                    guard self.bridge.verified(id) else { continue }
                    do {
                        try await self.roomAPI.groupSong(current, song: .init(id: id, businessID: nil), next: false)
                        added += 1
                    } catch is CancellationError { throw CancellationError() }
                    catch { continue }
                    try self.checkRoomContext()
                }
                return added
            }
            let fresh = try await self.roomAPI.update(current, position: self.roomPosition, playing: self.roomPlaying)
            try self.checkRoomContext()
            guard fresh.hasQueue, self.listeningRoom?.id == roomID else { throw RoomPlaybackIssue.changed }
            var ids = fresh.tracks.map(\.id)
            var existing = Set(ids)
            var added = 0
            for id in verifiedIDs where ids.count < 300 && existing.insert(id).inserted {
                ids.append(id)
                added += 1
            }
            guard added > 0 else { return 0 }
            try await self.verifyRoomQueue(fresh)
            try self.checkRoomContext()
            guard verifiedIDs.allSatisfy({ self.bridge.verified($0) }) else { throw RoomPlaybackIssue.unknown }
            try await self.roomAPI.replaceDuetQueue(fresh, ids: ids, version: self.nextRoomSequence())
            try self.checkRoomContext()
            let confirmed = try await self.roomAPI.update(fresh, position: self.roomPosition, playing: self.roomPlaying)
            try self.checkRoomContext()
            guard confirmed.hasQueue, confirmed.tracks.map(\.id) == ids else { throw RoomPlaybackIssue.changed }
            return added
        }
    }

    private func importPending(_ room: NetEaseListeningRoom) {
        let items = Array(bridge.pending.prefix(299))
        guard !items.isEmpty, let source = bridge.model?.selectedMusicService else { return }
        roomImport?.cancel()
        roomImport = Task { [weak self] in
            var added = 0, denied = 0, uncertain = 0
            let chunkSize = 10
            for start in stride(from: 0, to: items.count, by: chunkSize) {
                let chunk = items[start..<min(items.count, start + chunkSize)]
                var verifiedIDs: [String] = []
                for item in chunk {
                    do {
                        try await Task.sleep(for: .milliseconds(250))
                        guard let self, room.id == listeningRoom?.id,
                              bridge.model?.selectedMusicService == source else { return }
                        let pair = try await bridge.match(item, for: source)
                        guard !Task.isCancelled, listeningRoom?.id == room.id,
                              bridge.model?.selectedMusicService == source else { return }
                        if let id = NetEaseRoomInvite.numericID(pair.room.spotifyID), !verifiedIDs.contains(id) {
                            verifiedIDs.append(id)
                        } else {
                            uncertain += 1
                        }
                    } catch is CancellationError { return }
                    catch RoomPlaybackIssue.denied(_) { denied += 1 }
                    catch { uncertain += 1 }
                }
                guard !verifiedIDs.isEmpty else { continue }
                guard let self, room.id == listeningRoom?.id,
                      bridge.model?.selectedMusicService == source else { return }
                while roomBusy || roomSync != nil {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled, room.id == listeningRoom?.id else { return }
                }
                do {
                    let written = try await appendImportedBatch(verifiedIDs, roomID: room.id)
                    added += written
                    if written < verifiedIDs.count { uncertain += verifiedIDs.count - written }
                } catch is CancellationError { return }
                catch { uncertain += verifiedIDs.count }
            }
            guard let self, !Task.isCancelled, listeningRoom?.id == room.id else { return }
            roomActivity.status("待播队列已导入 \(added) 首，跳过 \(denied + uncertain) 首（不可播 \(denied)，无法确认或写入 \(uncertain)）。", symbol: "music.note.list")
        }
    }

    func changeRoomSource(to service: MusicServiceID) async throws {
        guard let model = bridge.model else { throw CancellationError() }
        let old = model.selectedMusicService
        guard service != old else { return }
        do {
            try await withRoomOperation {
                guard let room = listeningRoom else { throw NetEaseRoomError.roomChanged }
                try bridge.authorize(service)
                if let id = room.clock?.track.id {
                    if service == .netease { _ = try await catalog.audio(id, quality: quality) }
                    else { _ = try await bridge.resolveID(id, for: service) }
                }
                try checkRoomContext()
                if old != .netease, bridge.playing { try await bridge.pause() }
                try checkRoomContext()
                roomImport?.cancel()
                bridge.invalidate()
                audit = RoomQueueAudit()
                lastSyncedRoomTrackID = nil
                model.activateSource(service)
                do {
                    if service != .netease {
                        try? await model.currentPlayback.refresh()
                        for _ in 0..<15 {
                            try checkRoomContext()
                            if model.playbackSnapshot != nil { break }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        try await bridge.capture()
                    }
                    try checkRoomContext()
                    var fresh = try await roomAPI.update(room, position: room.clock?.target(at: ProcessInfo.processInfo.systemUptime) ?? 0,
                                                         playing: room.clock?.playing == true)
                    try checkRoomContext()
                    fresh.isHost = room.isHost || fresh.isHost
                    if !fresh.hasRoster { fresh.members = room.members }
                    if !fresh.hasQueue { fresh.tracks = room.tracks }
                    listeningRoom = fresh
                    if service == .netease { try await applyRoomClock(fresh.clock) }
                    else {
                        try await bridge.sync(fresh.clock, paused: roomPausedLocally)
                        lastSyncedRoomTrackID = fresh.clock?.track.id
                    }
                } catch {
                    if service != .netease {
                        let stopped = await bridge.stopConfirmed(timeoutMS: 600)
                        try checkRoomContext()
                        guard stopped else {
                            // Keep control of the possibly audible player until it can be stopped.
                            roomPausedLocally = true
                            throw RoomPlaybackIssue.device
                        }
                    }
                    guard listeningRoom?.id == room.id, model.selectedMusicService == service else { throw CancellationError() }
                    bridge.invalidate()
                    model.activateSource(old)
                    throw error
                }
            }
        } catch {
            await synchronizeRoom()
            throw error
        }
        await synchronizeRoom()
    }

    private func skipRoom(forward: Bool) async throws {
        try await sendRoomControl { room in
            if room.kind == .group {
                guard forward, let track = room.clock?.track, track.businessID != nil else {
                    throw NetEaseRoomError.controlsUnavailable
                }
                try await self.roomAPI.groupSong(room, song: track, next: true)
            } else {
                let current = room.tracks.firstIndex { $0.id == room.clock?.track.id } ?? (forward ? -1 : 0)
                let index = current + (forward ? 1 : -1)
                guard room.tracks.indices.contains(index) else { throw NetEaseRoomError.controlsUnavailable }
                if self.bridge.external, let source = self.bridge.model?.selectedMusicService {
                    _ = try await self.bridge.resolveID(room.tracks[index].id, for: source)
                    try self.checkRoomContext()
                }
                try await self.sendDuetCommand(room, "GOTO", song: room.tracks[index].id, playing: true, position: 0)
            }
        }
    }

    private func sendDuetCommand(_ room: NetEaseListeningRoom, _ action: String, song: String? = nil,
                                 playing: Bool, position: Double) async throws {
        guard let song = song ?? room.clock?.track.id else { throw NetEaseRoomError.selectSong }
        try await roomAPI.duetCommand(room, action, song: song, former: room.clock?.track.id,
                                      position: position, playing: playing, sequence: nextRoomSequence())
        try checkRoomContext()
    }

    private func nextRoomSequence() -> Int64 {
        roomCommandSequence = max(roomCommandSequence + 1, Int64(Date().timeIntervalSince1970 * 1000))
        return roomCommandSequence
    }

    private func sendRoomControl(_ action: (NetEaseListeningRoom) async throws -> Void) async throws {
        try await withRoomOperation {
            guard let room = self.listeningRoom else { throw NetEaseRoomError.roomChanged }
            try await action(room)
        }
        await synchronizeRoom()
    }

    private func checkRoomContext() throws {
        try Task.checkCancellation()
        if let lease = Self.roomLease, lease != roomGeneration { throw CancellationError() }
        guard selected || bridge.external, session.currentState.connected, account == session.profile?.id else { throw CancellationError() }
    }

    private func withRoomOperation<T>(_ action: () async throws -> T) async throws -> T {
        guard selected || bridge.external, session.currentState.connected else { throw NetEaseError.expired }
        guard !roomBusy else { throw NetEaseRoomError.roomChanged }
        let token = roomGeneration, context = session.currentState.contextID
        roomBusy = true
        defer { if token == roomGeneration { roomBusy = false } }
        if let current = roomSync {
            current.cancel()
            await current.value
        }
        guard token == roomGeneration, context == session.currentState.contextID else { throw CancellationError() }
        do {
            let result = try await Self.$roomLease.withValue(token) { try await action() }
            guard token == roomGeneration, context == session.currentState.contextID else { throw CancellationError() }
            roomNotice = nil
            return result
        } catch {
            guard token == roomGeneration, context == session.currentState.contextID else { throw CancellationError() }
            if listeningRoom == nil { bridge.discardUncommittedBackup() }
            throw error
        }
    }
}
