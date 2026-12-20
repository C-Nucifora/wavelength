import Foundation
import Combine
import AppKit

enum AppPage: String, CaseIterable { case getStarted, discover, listening }
enum HistoryOperation: Equatable { case idle, readingFile, parsing, scanning, importing, forgetting }

@MainActor final class AppModel: ObservableObject {
    @Published var page: AppPage = .getStarted
    @Published private(set) var history: HistoryResponse?
    @Published private(set) var historyPreview: HistoryPreview?
    @Published var historySource: String? {
        didSet {
            guard historySource != oldValue else { return }
            guard !suppressHistorySourceRefresh else { return }
            historyQueryRevision += 1
            history?.page = nil
            guard connected, historySource != nil else { return }
            let revision = historyQueryRevision; let session = epoch
            Task {
                guard revision == historyQueryRevision, session == epoch else { return }
                await loadHistory(kind: historyKind, offset: historyOffset)
            }
        }
    }
    @Published private(set) var historyOperation: HistoryOperation = .idle
    @Published private(set) var historyScanInFlight = false
    @Published private(set) var pendingHistorySeed: HistorySuggestion?
    @Published var settings = SeedRequest() {
        didSet {
            if settings.mode != oldValue.mode || settings.seed != oldValue.seed || settings.country != oldValue.country {
                resetArtistSearch()
            }
        }
    }
    @Published private(set) var artistMatches: [CatalogArtist] = []
    @Published private(set) var chosenArtist: CatalogArtist?
    private var artistSearchRevision = 0
    @Published var includeAI = false {
        didSet {
            guard !restoringLockedSetting else { return }
            guard includeAI != oldValue else { return }
            guard !activeJob else { restoringLockedSetting = true; includeAI = oldValue; restoringLockedSetting = false; return }
            invalidatePreflight()
            if !includeAI { selected.subtract(draft?.tracks.filter { $0.provenance.kind == "ai" }.map(\.id) ?? []) }
        }
    }
    @Published private(set) var draft: Draft?
    @Published private(set) var selected = Set<String>()
    @Published private(set) var removed = Set<String>()
    @Published var name = "" {
        didSet {
            if !restoringLockedSetting && activeJob && name != oldValue {
                restoringLockedSetting = true; name = oldValue; restoringLockedSetting = false
            }
        }
    }
    @Published private(set) var job: MusicJob?
    @Published private(set) var coverThumbnail: NSImage?
    private var coverThumbnailKey: String?
    @Published private(set) var preflight: Preflight?
    @Published private(set) var catalogAvailability: Preflight?
    @Published private(set) var genres: [Genre] = []
    @Published private(set) var musicStatus: MusicStatus?
    @Published private(set) var connected = false
    @Published private(set) var starting = false
    @Published private(set) var busy = false
    @Published private(set) var pendingMusicRequest = false
    @Published private(set) var musicWriteUnconfirmed = false
    @Published var message = "Starting the local engine…"
    @Published var error: String?
    @Published var genreError: String?
    private(set) var selectionRevision = 0
    private var preflightExpiry = Date.distantPast
    private var api: APIClient?
    let engine: EngineController
    let musicConnection: MusicConnection
    private var connectionUpdates: AnyCancellable?
    private var polling: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var epoch = 0
    private var jobRevision = 0
    private var restoringLockedSetting = false
    private var historyOperationRevision = 0
    private var historyQueryRevision = 0
    private var historyKind = "artists"
    private var historyOffset = 0
    private var historyScanOwner: UUID?
    private var historyScanEpoch: Int?
    private var historyLoading: Task<Void, Never>?
    private var historyPreviewTask: Task<HistoryPreview, Error>?
    private var suppressHistorySourceRefresh = false
    private var pendingHistoryDraftID: String?
    private let historyFileReader: @Sendable (URL) async throws -> Data
    init(engine: EngineController? = nil, historyFileReader: @escaping @Sendable (URL) async throws -> Data = { try await HistoryFileReader.read($0) }) {
        self.engine = engine ?? EngineController()
        self.musicConnection = MusicConnection(resources: self.engine.resources)
        self.historyFileReader = historyFileReader
        connectionUpdates = musicConnection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    var building: Bool { draft?.status == "building" }
    var activeJob: Bool { pendingMusicRequest || musicWriteUnconfirmed || job?.active == true || musicConnection.busy }
    var canManageConnection: Bool { connected && !busy && !activeJob && !historyScanInFlight }
    var visibleTracks: [DraftTrack] { draft?.tracks.filter { !removed.contains($0.id) } ?? [] }
    var canSearchArtists: Bool { connected && !busy && !building && !activeJob && !historyScanInFlight && settings.mode == "discography" && !settings.seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.seed.utf16.count <= 120 }
    var canPreview: Bool { connected && !busy && !building && !activeJob && !historyScanInFlight && !settings.seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.seed.utf16.count <= 120 && (settings.mode == "discography" ? chosenArtist != nil : (1...50).contains(settings.count)) }
    var canCheck: Bool { connected && !busy && !historyScanInFlight && !building && !activeJob && draft?.status == "ready" && !selected.isEmpty }
    private var validPlaylistName: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= 150 && !trimmed.unicodeScalars.contains { $0.value < 32 }
    }
    var canCreate: Bool { connected && !busy && !historyScanInFlight && !building && !activeJob && draft?.status == "ready" && !selected.isEmpty && validPlaylistName && preflight != nil && (preflight?.unavailableCatalogTracks ?? 0) == 0 && Date() < preflightExpiry }
    var canDeselectUnavailable: Bool { canCheck && visibleTracks.contains { selected.contains($0.id) && unavailableStorefront(for: $0) != nil } }
    var canScanHistory: Bool { connected && !busy && !building && !activeJob && !historyScanInFlight && historyOperation == .idle }
    var suggestionNames: [Genre] { Array(genres.filter { settings.seed.isEmpty || $0.name.localizedCaseInsensitiveContains(settings.seed) }.prefix(7)) }
    func invalidatePreflight(clearAvailability: Bool = false) {
        selectionRevision += 1; preflight = nil; preflightExpiry = .distantPast
        if clearAvailability { catalogAvailability = nil }
    }
    private func expirePreflightIfNeeded() {
        guard preflight != nil, Date() >= preflightExpiry else { return }
        invalidatePreflight()
        if connected && !busy && !activeJob && !building && !historyScanInFlight {
            message = "Catalog check expired. Check selection again before creating."
        }
    }
    func unavailableStorefront(for track: DraftTrack) -> String? {
        guard let check = catalogAvailability, check.unavailableCatalogIds?.contains(String(track.catalogId)) == true else { return nil }
        return check.storefront?.uppercased() ?? "your storefront"
    }
    func deselectUnavailable() {
        guard canDeselectUnavailable else { return }
        selected.subtract(visibleTracks.filter { unavailableStorefront(for: $0) != nil }.map(\.id))
        invalidatePreflight()
        message = selected.isEmpty ? "Unavailable songs deselected. Select songs to check before creating." : "Unavailable songs deselected. Check the remaining selection again before creating."
    }
    func setSelected(_ id: String, _ value: Bool) {
        guard !building, !activeJob, let track = draft?.tracks.first(where: { $0.id == id }), !removed.contains(id) else { return }
        guard !value || includeAI || track.provenance.kind != "ai" else { return }
        guard selected.contains(id) != value else { return }
        invalidatePreflight()
        if value { selected.insert(id) } else { selected.remove(id) }
    }
    func remove(_ id: String) {
        guard !building, !activeJob, draft?.tracks.contains(where: { $0.id == id }) == true, !removed.contains(id) else { return }
        invalidatePreflight(); selected.remove(id); removed.insert(id)
    }
    func receiveDraft(_ incoming: Draft) {
        let changed = draft?.id != incoming.id
        let wasBuilding = building
        draft = incoming
        if changed {
            removed = []
            selected = Set(incoming.tracks.filter { $0.selected && $0.match == "exact" && (includeAI || $0.provenance.kind != "ai") }.map(\.id))
            name = incoming.title
            invalidatePreflight(clearAvailability: true)
        } else if wasBuilding && incoming.status == "ready" {
            // Discovery publishes its tracks only when the draft finishes.
            selected = Set(incoming.tracks.filter { $0.selected && $0.match == "exact" && !removed.contains($0.id) && (includeAI || $0.provenance.kind != "ai") }.map(\.id))
        }
    }
    func acceptPreflight(_ incoming: Preflight, revision: Int) {
        guard revision == selectionRevision else { return }
        if let generation = incoming.generation, let current = musicStatus?.generation, generation != current { return }
        preflight = incoming
        catalogAvailability = incoming
        preflightExpiry = incoming.expiresAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date().addingTimeInterval(600)
    }
    func acceptMusicStatus(_ incoming: MusicStatus) {
        if incoming.generation != musicStatus?.generation { invalidatePreflight(clearAvailability: true); resetArtistSearch() }
        musicStatus = incoming
    }
    func acceptJob(_ incoming: MusicJob?) {
        job = incoming
        let key = incoming.flatMap { value in value.cover?.imageHash.map { value.id + ":" + $0 } }
        guard key != coverThumbnailKey else { return }
        coverThumbnailKey = key; coverThumbnail = nil
        guard let incoming, let hash = incoming.cover?.imageHash else { return }
        let id = incoming.id
        Task {
            let bytes = await Task.detached { try? PlaylistCover.thumbnailData(jobID: id, expectedHash: hash) }.value
            guard coverThumbnailKey == key, job?.id == id, job?.cover?.imageHash == hash else { return }
            coverThumbnail = bytes.flatMap { NSImage(data: $0) }
        }
    }
    func connectionAction(_ action: String) async {
        guard canManageConnection else { return }
        let session = epoch
        invalidatePreflight(clearAvailability: true)
        switch action {
        case "save": await musicConnection.save(expectedGeneration: musicStatus?.generation)
        case "check": await musicConnection.check(expectedGeneration: musicStatus?.generation)
        case "disconnect": await musicConnection.disconnect(expectedGeneration: musicStatus?.generation)
        default: return
        }
        guard session == epoch else { return }
        if let status = musicConnection.status { acceptMusicStatus(status); message = status.message }
        if let error = musicConnection.error { self.error = error }
    }
    func applyProvenance(artistID: Int, provenance: Provenance) {
        invalidatePreflight()
        if var value = draft {
            for index in value.tracks.indices where value.tracks[index].artistId == artistID {
                value.tracks[index].provenance = provenance
                if !includeAI && provenance.kind == "ai" { selected.remove(value.tracks[index].id) }
            }
            draft = value
        }
    }
    func start() {
        guard !starting, !connected else { return }
        starting = true
        epoch += 1
        let revision = epoch
        startup?.cancel()
        startup = Task { await initialize(revision: revision) }
    }
    private func initialize(revision: Int) async {
        guard !Task.isCancelled, revision == epoch else { return }
        connected = false; error = nil; message = "Starting the local engine…"
        resetHistorySession()
        resetArtistSearch()
        polling?.cancel()
        invalidatePreflight(clearAvailability: true)
        do {
            let client = try await engine.start()
            try Task.checkCancellation()
            guard revision == epoch else { return }
            api = client
            let ready: ReadyResponse = try await client.call("/api/ready")
            try Task.checkCancellation()
            guard revision == epoch else { return }
            acceptJob(ready.activeJob)
            busy = false; pendingMusicRequest = false
            musicWriteUnconfirmed = false
            connected = true; starting = false; message = "Ready to preview. Connect to Apple Music before creating a playlist."
            page = draft != nil || activeJob ? .discover : .getStarted
            polling = Task { await poll(revision: revision) }
            historyLoading = Task { await loadHistory() }
            do {
                let response: GenresResponse = try await client.call("/api/genres")
                guard revision == epoch else { return }
                genres = response.genres; genreError = nil
            } catch {
                if revision == epoch, !Task.isCancelled { genreError = error.localizedDescription }
            }
        } catch {
            guard revision == epoch else { return }
            if !Task.isCancelled { self.error = error.localizedDescription; message = "Startup failed. Retry to start the local engine." }
            starting = false
        }
    }
    func shutdown() async {
        resetHistorySession()
        resetArtistSearch()
        invalidatePreflight(clearAvailability: true)
        musicConnection.stop()
        epoch += 1; startup?.cancel(); polling?.cancel(); starting = false; connected = false; api = nil
        busy = false; pendingMusicRequest = false
        await engine.stop()
    }
    private func poll(revision: Int) async {
        while !Task.isCancelled && epoch == revision {
            do {
                try await Task.sleep(for: .milliseconds(800))
                guard engine.running else { connected = false; api = nil; error = "The local engine stopped. Retry startup to restore saved work."; return }
                guard let api else { return }
                expirePreflightIfNeeded()
                if musicWriteUnconfirmed {
                    let ready: ReadyResponse = try await api.call("/api/ready")
                    guard epoch == revision else { continue }
                    acceptJob(ready.activeJob); musicWriteUnconfirmed = false
                    message = ready.activeJob?.message ?? "Confirmed saved Music status."
                }
                if let current = draft, current.status == "building" {
                    let incoming: Draft = try await api.call("/api/drafts/\(current.id)")
                    guard epoch == revision, draft?.id == current.id, draft?.status == "building" else { continue }
                    receiveDraft(incoming)
                    message = incoming.error ?? incoming.progress.message
                }
                if let current = job, current.active {
                    let jobVersion = jobRevision
                    let incoming: MusicJob = try await api.call("/api/jobs/\(current.id)")
                    guard epoch == revision, jobRevision == jobVersion, job?.id == current.id, job?.active == true else { continue }
                    acceptJob(incoming); message = incoming.message
                }
            } catch {
                guard !Task.isCancelled, epoch == revision else { return }
                if !engine.running { connected = false; api = nil; self.error = "The local engine stopped. Retry startup to restore saved work."; return }
                self.error = "Could not refresh saved progress. \(error.localizedDescription)"
            }
        }
    }
    private func perform(_ action: (APIClient) async throws -> Void) async {
        guard !busy, connected, let client = api else { return }
        let session = epoch
        busy = true; error = nil
        defer { if session == epoch { busy = false } }
        do { try await action(client) } catch {
            if session == epoch, !Task.isCancelled, !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
    private func resetArtistSearch() {
        artistSearchRevision += 1; artistMatches = []; chosenArtist = nil
    }
    func searchArtists() async {
        guard canSearchArtists else { return }
        resetArtistSearch()
        let revision = artistSearchRevision; let session = epoch
        let term = settings.seed.trimmingCharacters(in: .whitespacesAndNewlines)
        let country = settings.country
        await perform { client in
            message = "Searching Apple Music artists…"
            do {
                let response: CatalogArtistsResponse = try await client.call("/api/artists/search", body: ["term": term, "country": country])
                guard session == epoch, revision == artistSearchRevision, settings.mode == "discography" else { return }
                artistMatches = response.artists
                message = response.artists.isEmpty ? "No artists found. Try another name." : "Choose the artist below, then preview their releases."
            } catch {
                guard session == epoch, revision == artistSearchRevision else { return }
                throw error
            }
        }
    }
    func chooseArtist(_ artist: CatalogArtist) {
        guard canSearchArtists, artistMatches.contains(where: { $0.id == artist.id }) else { return }
        chosenArtist = artist
    }
    func preview() async {
        guard canPreview else { return }
        let session = epoch
        await perform { client in
            var request = settings; request.includeAI = includeAI
            if request.mode == "discography", let artist = chosenArtist { request.seed = artist.name; request.artistId = artist.id }
            let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
            let incoming: Draft = try await client.call("/api/drafts", body: body)
            guard session == epoch else { return }
            receiveDraft(incoming); message = incoming.error ?? incoming.progress.message
        }
    }
    func cancelPreview() async {
        guard building, let id = draft?.id else { return }
        let session = epoch
        await perform { client in
            let incoming: Draft = try await client.call("/api/drafts/\(id)/cancel", body: [:])
            guard session == epoch, draft?.id == id else { return }
            receiveDraft(incoming); invalidatePreflight()
            message = incoming.status == "cancelled" ? "Preview cancelled. Build another preview when ready." : (incoming.error ?? incoming.progress.message)
        }
    }
    private var selectionBody: [String: Any] { ["draftId": draft?.id ?? "", "trackIds": visibleTracks.filter { selected.contains($0.id) }.map(\.id), "includeAI": includeAI] }
    func checkLibrary() async {
        guard canCheck else { return }
        invalidatePreflight(clearAvailability: true)
        let revision = selectionRevision; let session = epoch
        let body = selectionBody
        await perform { client in
            message = "Checking the Apple Music session and catalog availability."
            let result: Preflight = try await client.call("/api/preflight", body: body)
            guard session == epoch else { return }
            acceptPreflight(result, revision: revision)
            if preflight == nil {
                message = revision != selectionRevision ? "Selection changed. Check again." : "Apple Music connection changed. Check connection and selection again."
            } else {
                message = (preflight?.unavailableCatalogTracks ?? 0) > 0 ? "Some songs are unavailable in this storefront. Deselect unavailable songs, then check the remaining selection again." : "Catalog check complete. Review the counts before creating."
            }
        }
    }
    func create() async {
        expirePreflightIfNeeded()
        guard canCreate, let id = preflight?.id else { return }
        var body = selectionBody; body["name"] = name.trimmingCharacters(in: .whitespacesAndNewlines); body["preflightId"] = id
        invalidatePreflight()
        await perform { client in try await submitMusicJob("/api/jobs", body: body, using: client) }
    }
    private func submitMusicJob(_ path: String, body: [String: Any], using client: APIClient, updating id: String? = nil) async throws {
        let submissionEpoch = epoch
        pendingMusicRequest = true
        defer { if submissionEpoch == epoch { pendingMusicRequest = false } }
        jobRevision += 1
        do {
            let incoming: MusicJob = try await client.call(path, body: body)
            guard epoch == submissionEpoch else { throw CancellationError() }
            if let id, job?.id != id { return }
            acceptJob(incoming)
            message = incoming.message
        } catch {
            let submissionError = error
            guard epoch == submissionEpoch else { throw submissionError }
            // The engine may have started work before its POST response failed.
            do {
                let ready: ReadyResponse = try await client.call("/api/ready")
                guard epoch == submissionEpoch else { throw CancellationError() }
                let previous = job
                acceptJob(ready.activeJob)
                musicWriteUnconfirmed = false
                if let saved = ready.activeJob, saved.id != previous?.id || saved.updatedAt != previous?.updatedAt || saved.state != previous?.state {
                    message = "Restored saved playlist progress. \(saved.message)"
                    return
                }
            } catch {
                if epoch == submissionEpoch {
                    musicWriteUnconfirmed = true
                    message = "Could not confirm saved Music work. Controls stay locked while the app checks again."
                }
            }
            throw submissionError
        }
    }
    func jobAction(_ action: String) async {
        guard let current = job, ["cancel", "retry", "open"].contains(action) else { return }
        guard action == "cancel" || !historyScanInFlight else { return }
        guard action != "cancel" || current.songActive else { return }
        guard action != "retry" || (!activeJob && !building && current.retryable) else { return }
        if action == "retry", current.includeAI == true, !includeAI { error = "This saved job includes AI artists. Turn Include AI artists on to retry it."; return }
        let session = epoch
        await perform { client in
            if action == "open" {
                let _: OKResponse = try await client.call("/api/jobs/\(current.id)/open", body: [:])
                guard session == epoch else { return }
                message = "Opened the playlist in Music."
            } else if action == "retry" {
                try await submitMusicJob("/api/jobs/\(current.id)/retry", body: ["includeAI": includeAI], using: client, updating: current.id)
            } else {
                jobRevision += 1
                let incoming: MusicJob = try await client.call("/api/jobs/\(current.id)/cancel", body: [:])
                guard session == epoch, job?.id == current.id else { return }
                acceptJob(incoming); message = job?.message ?? "Job updated"
            }
        }
    }
    func coverAction(_ action: String) async {
        guard let current = job, current.coverAction == action, !activeJob, !historyScanInFlight, !building else { return }
        await perform { client in
            try await submitMusicJob("/api/jobs/\(current.id)/\(action)", body: [:], using: client, updating: current.id)
        }
    }
    func saveProvenance(track: DraftTrack, kind: String, evidence: String) async -> Bool {
        guard evidence.utf16.count <= 2000, ["unknown", "human", "ai"].contains(kind), !building, !activeJob else { return false }
        var saved = false
        let session = epoch
        await perform { client in
            invalidatePreflight()
            let _: OKResponse = try await client.call("/api/provenance", body: ["artistId": track.artistId, "kind": kind, "evidence": evidence])
            guard session == epoch else { return }
            let trimmed = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
            applyProvenance(artistID: track.artistId, provenance: Provenance(kind: kind, evidence: trimmed.isEmpty ? [] : [trimmed], note: "Personal classification, not independently verified")); saved = true; message = "Saved the artist assessment. Check the selection again before creating."
        }
        return saved
    }
    func refreshMusicStatus() async {
        await perform { client in
            let result: StatusResponse = try await client.call("/api/status")
            guard api === client else { return }
            acceptMusicStatus(result.music); message = result.music.message
        }
    }
    private func resetHistorySession() {
        historyOperationRevision += 1; historyQueryRevision += 1
        historyLoading?.cancel(); historyLoading = nil
        historyPreviewTask?.cancel(); historyPreviewTask = nil
        historyScanOwner = nil; historyScanEpoch = nil; historyScanInFlight = false
        historyOperation = .idle; historyPreview = nil; cancelHistorySeed()
    }
    private func setHistorySourceWithoutRefresh(_ source: String?) {
        suppressHistorySourceRefresh = true
        historySource = source
        suppressHistorySourceRefresh = false
    }
    private func currentHistoryOperation(_ revision: Int, _ session: Int) -> Bool {
        revision == historyOperationRevision && session == epoch
    }
    private func finishHistoryOperation(_ revision: Int, _ session: Int) {
        if currentHistoryOperation(revision, session) { historyOperation = .idle }
    }
    private func mergeHistorySummaries(_ incoming: HistoryResponse) {
        let oldPage = history?.page
        history = HistoryResponse(sources: incoming.sources, preferredSource: incoming.preferredSource, page: oldPage)
        if !incoming.sources.contains(where: { $0.source == historySource }) {
            setHistorySourceWithoutRefresh(incoming.preferredSource)
            history?.page = nil
        }
        if let source = incoming.sources.first(where: { $0.source == historySource }), !source.pageKinds.contains(historyKind) {
            historyKind = "artists"; historyOffset = 0
            history?.page = nil
        }
    }
    func selectHistorySource(_ source: String) {
        guard source != historySource, history?.sources.contains(where: { $0.source == source }) == true else { return }
        historyKind = "artists"; historyOffset = 0
        historySource = source
    }
    func loadHistory(kind: String = "artists", offset: Int = 0) async {
        guard connected, let client = api else { return }
        var requestedKind = kind; var requestedOffset = offset
        if let history, let source = historySource, !history.sources.contains(where: { $0.source == source }) {
            setHistorySourceWithoutRefresh(history.preferredSource)
            if let preferred = historySource, let summary = history.sources.first(where: { $0.source == preferred }), !summary.pageKinds.contains(requestedKind) {
                requestedKind = "artists"; requestedOffset = 0
            }
        }
        guard ["artists", "albums", "tracks", "genres", "daily", "monthly", "hourly"].contains(requestedKind), (0...100000).contains(requestedOffset), historySource == nil || ["library", "export"].contains(historySource!) else {
            error = "Invalid listening history page."; return
        }
        historyKind = requestedKind; historyOffset = requestedOffset
        historyQueryRevision += 1
        let revision = historyQueryRevision; let session = epoch; let source = historySource
        var components = URLComponents()
        components.path = "/api/history"
        components.queryItems = [URLQueryItem(name: "kind", value: requestedKind), URLQueryItem(name: "offset", value: String(requestedOffset)), URLQueryItem(name: "limit", value: "50"), URLQueryItem(name: "timeZone", value: TimeZone.current.identifier)]
        if let source { components.queryItems?.append(URLQueryItem(name: "source", value: source)) }
        do {
            let incoming: HistoryResponse = try await client.call(components.string!)
            guard session == epoch, revision == historyQueryRevision, source == historySource, requestedKind == historyKind, requestedOffset == historyOffset else { return }
            history = incoming
            if !incoming.sources.contains(where: { $0.source == source }) {
                setHistorySourceWithoutRefresh(incoming.preferredSource)
                guard let preferred = incoming.preferredSource,
                      let summary = incoming.sources.first(where: { $0.source == preferred }) else { history?.page = nil; return }
                if incoming.page?.source == preferred, incoming.page?.kind == requestedKind, incoming.page?.offset == requestedOffset { return }
                history?.page = nil
                let supported = summary.pageKinds.contains(requestedKind)
                await loadHistory(kind: supported ? requestedKind : "artists", offset: supported ? requestedOffset : 0)
            }
        } catch {
            if session == epoch, revision == historyQueryRevision, !Task.isCancelled { self.error = "Could not read saved listening history. \(error.localizedDescription)" }
        }
    }
    func scanHistory() async {
        guard canScanHistory, let client = api else { return }
        historyOperationRevision += 1
        let revision = historyOperationRevision; let session = epoch; let owner = UUID()
        historyScanOwner = owner; historyScanEpoch = session; historyScanInFlight = true
        historyOperation = .scanning; error = nil; invalidatePreflight()
        message = "Music may ask for Automation permission. Scanning only reads library metadata."
        defer { finishHistoryOperation(revision, session) }
        do {
            let incoming: HistoryResponse
            do {
                defer {
                    if historyScanOwner == owner, historyScanEpoch == session {
                        historyScanOwner = nil; historyScanEpoch = nil; historyScanInFlight = false
                    }
                }
                incoming = try await client.call("/api/history/library", body: [:])
            }
            guard currentHistoryOperation(revision, session) else { return }
            mergeHistorySummaries(incoming)
            await loadHistory(kind: historyKind, offset: historyOffset)
        } catch {
            if currentHistoryOperation(revision, session), !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
    func previewHistoryFile(_ url: URL) async {
        guard connected, let client = api, historyOperation == .idle || historyOperation == .readingFile || historyOperation == .parsing else { return }
        historyPreviewTask?.cancel()
        historyOperationRevision += 1
        let revision = historyOperationRevision; let session = epoch
        historyPreview = nil; historyOperation = .readingFile; error = nil
        let reader = historyFileReader
        let task = Task<HistoryPreview, Error> {
            let data = try await reader(url)
            try Task.checkCancellation()
            guard currentHistoryOperation(revision, session) else { throw CancellationError() }
            historyOperation = .parsing
            return try await client.uploadCSV(data)
        }
        historyPreviewTask = task
        defer {
            if historyPreviewTask == task { historyPreviewTask = nil }
            finishHistoryOperation(revision, session)
        }
        do {
            let incoming = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard currentHistoryOperation(revision, session) else { return }
            historyPreview = incoming
        } catch {
            if currentHistoryOperation(revision, session), !Task.isCancelled, !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
    func importHistory(replace: Bool) async {
        guard connected, let client = api, let preview = historyPreview, historyOperation == .idle else { return }
        historyOperationRevision += 1
        let revision = historyOperationRevision; let session = epoch
        historyOperation = .importing; error = nil
        defer { finishHistoryOperation(revision, session) }
        do {
            let incoming: HistoryResponse = try await client.call("/api/history/import", body: ["token": preview.token, "replace": replace])
            guard currentHistoryOperation(revision, session) else { return }
            historyPreview = nil; mergeHistorySummaries(incoming)
            await loadHistory(kind: historyKind, offset: historyOffset)
        } catch {
            if currentHistoryOperation(revision, session), !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
    func dismissHistoryPreview() {
        guard historyOperation != .importing else { return }
        if historyOperation == .readingFile || historyOperation == .parsing {
            historyPreviewTask?.cancel(); historyPreviewTask = nil
            historyOperationRevision += 1; historyOperation = .idle
        }
        historyPreview = nil
    }
    func forgetHistory() async {
        guard connected, let client = api, historyOperation != .forgetting else { return }
        historyLoading?.cancel(); historyLoading = nil
        historyPreviewTask?.cancel(); historyPreviewTask = nil
        historyOperationRevision += 1; historyQueryRevision += 1
        let revision = historyOperationRevision; let session = epoch
        historyOperation = .forgetting; error = nil
        defer { finishHistoryOperation(revision, session) }
        do {
            let _: OKResponse = try await client.call("/api/history/forget", body: [:])
            guard currentHistoryOperation(revision, session) else { return }
            historyQueryRevision += 1
            historyKind = "artists"; historyOffset = 0
            history = HistoryResponse(sources: [], preferredSource: nil, page: nil)
            historySource = nil; historyPreview = nil; cancelHistorySeed()
        } catch {
            if currentHistoryOperation(revision, session), !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
    private func validHistorySeed(_ suggestion: HistorySuggestion) -> Bool {
        !suggestion.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && suggestion.artist.utf16.count <= 120 && !suggestion.artist.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
    func requestHistorySeed(_ suggestion: HistorySuggestion) {
        guard validHistorySeed(suggestion), !busy, !building, !activeJob else { return }
        if let draft { pendingHistorySeed = suggestion; pendingHistoryDraftID = draft.id; return }
        applyHistorySeed(suggestion)
    }
    func confirmHistorySeed() {
        guard let suggestion = pendingHistorySeed, validHistorySeed(suggestion), !busy, !building, !activeJob, draft?.id == pendingHistoryDraftID else { return }
        applyHistorySeed(suggestion)
    }
    func cancelHistorySeed() { pendingHistorySeed = nil; pendingHistoryDraftID = nil }
    private func applyHistorySeed(_ suggestion: HistorySuggestion) {
        draft = nil; selected = []; removed = []; name = ""; invalidatePreflight(clearAvailability: true); cancelHistorySeed()
        settings.mode = "artist"; settings.seed = suggestion.artist; page = .discover
    }
}
