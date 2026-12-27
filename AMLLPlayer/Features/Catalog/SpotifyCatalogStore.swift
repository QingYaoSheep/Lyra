import Foundation
import Observation

@MainActor
@Observable
final class MusicCatalogPageState {
    var scrollAnchor: String?
    private(set) var rows: [SpotifyCatalogRow] = []
    private(set) var next: URL?
    private(set) var total: Int?
    private(set) var error: SpotifyCatalogError?
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var visited = Set<URL>()
    @ObservationIgnored fileprivate weak var disk: CatalogSnapshotCache?

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        isLoading = false
    }

    func load(
        query: SpotifyCatalogQuery, provider: any SpotifyCatalogProviding,
        more: Bool = false, force: Bool = false
    ) async {
        if force {
            cancel()
        }
        guard !isLoading else { return }
        if !force, !more, let loadedAt, Date().timeIntervalSince(loadedAt) < 60 {
            return
        }
        if more, next == nil {
            return
        }
        if let error, !error.allowsRetry, !force {
            return
        }
        let epoch = UUID()
        generation = epoch
        let cursor = more ? next : nil
        isLoading = true
        error = nil
        let work = Task { [weak self] in
            do {
                if !more, !force, let self, self.rows.isEmpty,
                   let saved = await self.disk?.read(.page(query), as: CatalogSnapshotCache.Shelf.self),
                   self.generation == epoch {
                    self.rows = saved.rows
                    self.total = saved.total
                }
                try Task.checkCancellation()
                let page = try await provider.page(query, next: cursor)
                try Task.checkCancellation()
                guard let self, generation == epoch else { return }
                if !more {
                    visited.removeAll()
                }
                if let cursor {
                    visited.insert(cursor)
                }
                var seen = Set(more ? rows.map(\.id) : [])
                let unique = page.items.filter { seen.insert($0.id).inserted }
                rows = more ? rows + unique : unique
                if let anchor = scrollAnchor, !self.rows.contains(where: { $0.id == anchor }) {
                    scrollAnchor = nil
                }
                total = page.total
                disk?.write(CatalogSnapshotCache.Shelf(rows: Array(rows.prefix(300)), total: total), key: .page(query))
                next = page.next.flatMap { self.visited.contains($0) ? nil : $0 }
                loadedAt = Date()
            } catch is CancellationError {
                // Cancellation is not a user-visible network failure.
            } catch {
                guard let self, generation == epoch else { return }
                self.error = .presenting(error, service: provider.service)
            }
            guard let self, generation == epoch else { return }
            isLoading = false
        }
        task = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

@MainActor
@Observable
final class MusicCatalogDetailState {
    private(set) var value: SpotifyCatalogDetail?
    @ObservationIgnored fileprivate weak var disk: CatalogSnapshotCache?
    private var restored = false
    private(set) var error: SpotifyCatalogError?
    private(set) var isLoading = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        generation = UUID()
        task?.cancel()
        isLoading = false
    }

    func load(kind: SpotifyCatalogKind, id: String, scope: MusicResourceScope = .catalog, provider: any SpotifyCatalogProviding, force: Bool = false) async {
        if force {
            cancel()
        }
        guard !isLoading, force || value == nil || restored else { return }
        let epoch = UUID()
        generation = epoch
        isLoading = true
        error = nil
        let work = Task { [weak self] in
            do {
                let resource = MusicResourceID(service: provider.service, kind: kind, scope: scope, rawValue: id)
                if !force, let self, let saved = await self.disk?.read(.detail(resource), as: MusicCatalogDetail.self), self.generation == epoch {
                    self.value = saved
                    self.restored = true
                }
                try Task.checkCancellation()
                let detail = try await provider.detail(resource: resource)
                try Task.checkCancellation()
                guard let self, generation == epoch else { return }
                value = detail
                restored = false
                disk?.write(detail, key: .detail(resource))
            } catch is CancellationError {
            } catch {
                guard let self, generation == epoch else { return }
                self.error = .presenting(error, service: provider.service)
            }
            guard let self, generation == epoch else { return }
            isLoading = false
        }
        task = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: { work.cancel() }
    }
}

@MainActor
@Observable
final class MusicCatalogStore {
    private(set) var identity = UUID()
    private(set) var active = false
    private(set) var profile: SpotifyProfile?
    private(set) var profileError: SpotifyCatalogError?
    var searchLibrary = false
    var searchFilter: MusicCatalogKind? = nil
    var suggestions: [String] = []
    var searchHistory: [String] = []
    var searchText = ""
    var searchKind: SpotifyCatalogKind = .track
    @ObservationIgnored let provider: any SpotifyCatalogProviding
    let home: MusicHomeStore
    @ObservationIgnored private var pages: [SpotifyCatalogQuery: MusicCatalogPageState] = [:]
    @ObservationIgnored private var details: [String: MusicCatalogDetailState] = [:]
    @ObservationIgnored private var detailResources: [String: MusicResourceID] = [:]
    @ObservationIgnored private let historyDefaults: UserDefaults
    @ObservationIgnored private let snapshotRoot: URL
    @ObservationIgnored private var searchRequests = Set<MusicCatalogQuery>()
    @ObservationIgnored private var profileTask: Task<Void, Never>?

    init(provider: any SpotifyCatalogProviding, defaults: UserDefaults = .standard, snapshotRoot: URL = .cachesDirectory) {
        self.snapshotRoot = snapshotRoot
        self.provider = provider
        home = MusicHomeStore(provider: provider)
        historyDefaults = defaults
        searchHistory = defaults.stringArray(forKey: "music.search.history." + provider.service.rawValue) ?? []
    }

    @ObservationIgnored private var disk: CatalogSnapshotCache?
    var hasAccountCache: Bool { disk != nil }
    private(set) var accountEpoch = UUID()
    @ObservationIgnored private var managed = false
    @ObservationIgnored private var restoredProfile = false
    private var historyKey: String {
        disk?.historyKey ?? ((managed ? "music.search.guest." : "music.search.history.") + provider.service.rawValue)
    }

    @ObservationIgnored private var spotifyCredential: String?
    private var spotifyLinkKey: String { "music.cache.spotify.link.v1" }

    // A valid credential may reopen its last verified profile. A new credential
    // must resolve /me before looking at the previous account's files.
    func bindSpotifyCredential(_ credential: String?) {
        spotifyCredential = credential
        let link = historyDefaults.stringArray(forKey: spotifyLinkKey)
        guard let credential, let link, link.count == 2, link[0] == credential else {
            bindCache(nil)
            return
        }
        bindCache(link[1])
    }

    func bindCache(_ identity: String?, purge: Bool = false, preserveActiveLoads: Bool = false) {
        let service = provider.service
        let cache = identity.map { CatalogSnapshotCache(service: service, identity: $0, root: snapshotRoot) }
        if managed, !purge, cache?.historyKey == disk?.historyKey { return }
        let lastKey = "music.cache.owner." + service.rawValue
        let previous = historyDefaults.string(forKey: lastKey)
        let changedOwner = previous != nil && cache != nil && previous != cache?.historyKey
        let canPreserve = preserveActiveLoads && !purge && !changedOwner && cache != nil && disk == nil
        accountEpoch = UUID()
        managed = true
        if purge, service == .spotify {
            spotifyCredential = nil
            historyDefaults.removeObject(forKey: spotifyLinkKey)
        }
        if purge || changedOwner {
            historyDefaults.removeObject(forKey: "music.search.history." + service.rawValue)
            if let previous { historyDefaults.removeObject(forKey: previous) }
            historyDefaults.removeObject(forKey: lastKey)
            (disk ?? CatalogSnapshotCache(service: service, identity: "cleanup", root: snapshotRoot)).invalidate(purge: true)
            if snapshotRoot == URL.cachesDirectory { CatalogImageCache.shared.purgeDisk(service: service) }
        } else {
            disk?.invalidate(purge: false)
        }
        disk = cache
        home.disk = cache
        if let cache { historyDefaults.set(cache.historyKey, forKey: lastKey) }
        searchHistory = cache == nil ? [] : historyDefaults.stringArray(forKey: historyKey) ?? []
        if canPreserve {
            for (query, state) in pages {
                switch query {
                case .search, .librarySearch: break
                default: state.disk = cache
                }
            }
            for state in details.values { state.disk = cache }
            return
        }
        if profileTask != nil || profile != nil || !pages.isEmpty || !home.sections.isEmpty || !details.isEmpty {
            let wasActive = active
            reset()
            active = wasActive
        }
    }

    func rememberSearch(_ term: String) {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searchHistory = Array(([term] + searchHistory.filter { $0 != term }).prefix(20))
        if !managed || disk != nil { historyDefaults.set(searchHistory, forKey: historyKey) }
    }

    func removeSearch(_ term: String) {
        searchHistory.removeAll { $0 == term }
        if !managed || disk != nil { historyDefaults.set(searchHistory, forKey: historyKey) }
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        historyDefaults.removeObject(forKey: historyKey)
    }

    /// Each group owns a page state: one failure never erases sibling results.
    func loadSearch(_ request: MusicSearchRequest) async {
        let queries = Set(request.queries(supported: provider.searchKinds))
        for old in searchRequests.subtracting(queries) { discardSearch(old) }
        searchRequests = queries
        let tasks = queries.map { query in
            Task { @MainActor in await self.page(query).load(query: query, provider: self.provider) }
        }
        await withTaskCancellationHandler {
            for task in tasks { await task.value }
        } onCancel: {
            tasks.forEach { $0.cancel() }
        }
    }

    func cancelSearch() {
        searchRequests.forEach { discardSearch($0) }
        searchRequests.removeAll()
        suggestions = []
    }

    func activate() {
        active = true
    }

    func reset() {
        home.reset()
        active = false
        identity = UUID()
        profileTask?.cancel()
        profileTask = nil
        pages.values.forEach { $0.cancel() }
        details.values.forEach { $0.cancel() }
        pages.removeAll()
        details.removeAll()
        detailResources.removeAll()
        profile = nil
        restoredProfile = false
        profileError = nil
        searchText = ""
        searchKind = .track
        searchFilter = nil
        searchLibrary = false
        suggestions = []
        searchRequests.removeAll()
        provider.invalidate()
    }

    func page(_ query: SpotifyCatalogQuery) -> MusicCatalogPageState {
        if let existing = pages[query] {
            return existing
        }
        let state = MusicCatalogPageState()
        switch query {
        case .search, .librarySearch: break
        default: state.disk = disk
        }
        pages[query] = state
        return state
    }

    func detail(kind: SpotifyCatalogKind, id: String, scope: MusicResourceScope = .catalog) -> MusicCatalogDetailState {
        let key = "\(provider.service.rawValue):\(scope.rawValue):\(kind.rawValue):\(id)"
        if let state = details[key] {
            return state
        }
        let state = MusicCatalogDetailState()
        state.disk = disk
        details[key] = state
        detailResources[key] = .init(service: provider.service, kind: kind, scope: scope, rawValue: id)
        return state
    }

    func refreshContent() async {
        let epoch = identity
        let requestedPages = pages
        let requestedDetails = details
        for (query, state) in requestedPages {
            guard epoch == identity else { return }
            await state.load(query: query, provider: provider, force: true)
        }
        for (key, state) in requestedDetails {
            guard epoch == identity, let resource = detailResources[key] else { return }
            await state.load(kind: resource.kind, id: resource.rawValue, scope: resource.scope, provider: provider, force: true)
        }
    }

    func discardSearch(_ query: SpotifyCatalogQuery) {
        switch query { case .search, .librarySearch: break; default: return }
        pages.removeValue(forKey: query)?.cancel()
    }

    func loadProfile(force: Bool = false) async {
        guard active, force || profile == nil || restoredProfile else { return }
        if let profileTask, !force {
            await profileTask.value; return
        }
        profileTask?.cancel()
        let epoch = identity
        let work = Task { [weak self] in
            guard let self else { return }
            do {
                if !force, profile == nil, let saved = await disk?.read(.profile, as: MusicProfile.self), identity == epoch {
                    profile = saved
                    restoredProfile = true
                }
                try Task.checkCancellation()
                let value = try await provider.profile()
                try Task.checkCancellation()
                guard identity == epoch else { return }
                if let credential = spotifyCredential, provider.service == .spotify {
                    let account = CatalogSnapshotCache.fingerprint(value.accountID)
                    historyDefaults.set([credential, account], forKey: spotifyLinkKey)
                    bindCache(account, preserveActiveLoads: disk == nil)
                } else if provider.service != .appleMusic, let old = profile, old.accountID != value.accountID {
                    if managed { bindCache(nil, purge: true) } else { reset() }
                    activate()
                }
                profile = value
                restoredProfile = false
                disk?.write(value, key: .profile)
                profileError = nil
            } catch is CancellationError {
            } catch {
                guard identity == epoch else { return }
                profileError = .presenting(error, service: provider.service)
            }
        }
        profileTask = work
        await work.value
        if identity == epoch {
            profileTask = nil
        }
    }
}

// Existing Spotify call sites retain their source-compatible names.
typealias SpotifyCatalogStore = MusicCatalogStore
typealias SpotifyCatalogPageState = MusicCatalogPageState
typealias SpotifyCatalogDetailState = MusicCatalogDetailState
