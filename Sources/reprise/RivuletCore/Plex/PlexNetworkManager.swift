// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  PlexNetworkManager.swift
//  Rivulet
//
//  Adapted from plex_watchOS NetworkManager.swift
//  Original created by Bain Gurley on 4/19/24.
//
//  This manager handles all Plex API communication with:
//  - SSL/TLS handling for self-signed certificates
//  - Priority queue system for network requests
//  - Server discovery and authentication
//  - Library browsing and content fetching
//

import Foundation
import OSLog

// MARK: - Network Priority

enum NetworkPriority {
    case high      // Current playback / critical operations
    case medium    // GUI-affecting API calls
    case low       // Prefetching / background operations
}

// MARK: - Plex Network Manager

class PlexNetworkManager: NSObject, @unchecked Sendable {
    nonisolated static let shared = PlexNetworkManager()

    // Default timeout for requests
    private let defaultTimeout: TimeInterval = 30.0

    // URL session with custom delegate for self-signed certs
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = defaultTimeout
        configuration.timeoutIntervalForResource = defaultTimeout * 2
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// For a request PMS holds open on purpose. `session` caps every request
    /// at 60s; here the per-request timeout is the only limit.
    private lazy var longHoldSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = Self.liveTuneTimeout
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// PMS answers a tune only once the grab has started, and waits up to
    /// 300s for a tuner (its own log says so). On a busy Dispatcharr tunes took
    /// 30 to 176s. A client that hangs up earlier doesn't stop the tune: PMS
    /// finishes it anyway and holds the grab with nobody to release it.
    static let liveTuneTimeout: TimeInterval = 300

    /// A slow PMS takes 23 to 30s to answer one six-hour grid, and twice that
    /// for twelve hours, so the default 30s failed about half the time (#338).
    static let guideTimeout: TimeInterval = 120

    // Not private: callers inject a manager (see PlexProvider.init), so tests
    // subclass this to stub responses. App code still uses `.shared`.
    nonisolated override init() {
        super.init()
    }

    // MARK: - Core Request Methods

    /// Execute a request and return decoded data
    /// Decode OFF the main actor. This class inherits the module's default
    /// MainActor isolation, so a plain `JSONDecoder().decode` here ran on the
    /// MAIN thread — even when callers wrapped the request in Task.detached
    /// (the hop is defeated by the class's isolation). Launch payloads are
    /// large (/hubs 395KB, GUID-index libraries ~5MB each) and debug-build
    /// Codable is 5-20x slower, so main-actor decode was the dominant source
    /// of multi-second launch hitches on device. A detached child task runs
    /// the decode on the global executor; Data is Sendable, T must be.
    nonisolated private static func decodeDetached<T: Decodable & Sendable>(_ data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try decodeRepairingUTF8(T.self, from: data)
        }.value
    }

    /// PMS can echo a file path holding a non-UTF-8 byte (a Latin-1 "é"), and
    /// JSONDecoder then rejects the whole response, so a Home row goes blank
    /// (RIVULET-18). On that failure only, swap bad bytes for U+FFFD and retry.
    nonisolated static func decodeRepairingUTF8<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            guard String(data: data, encoding: .utf8) == nil else { throw error }
            return try JSONDecoder().decode(type, from: Data(String(decoding: data, as: UTF8.self).utf8))
        }
    }

    func request<T: Decodable & Sendable>(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout ?? defaultTimeout

        // Default headers
        request.addValue("application/json", forHTTPHeaderField: "Accept")

        // Add custom headers
        for (key, value) in headers {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let netStart = ProcessInfo.processInfo.systemUptime
        let (data, response) = try await (timeout == nil ? session : longHoldSession).data(for: request)
        let netMs = Int((ProcessInfo.processInfo.systemUptime - netStart) * 1000)
        // Startup-tracing: flag any slow call (the 30s timeout candidate). Path
        // only — query strings carry the auth token.
        if netMs > 750 {
            StartupTimer.mark("SLOW net \(netMs)ms \(url.path) (\(data.count)B)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            AppLog.plexNetwork.error("Invalid response type")
            throw PlexAPIError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            AppLog.plexNetwork.error("HTTP Error \(httpResponse.statusCode)")
            throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: data)
        }

        do {
            return try await Self.decodeDetached(data)
        } catch {
            AppLog.plexNetwork.error("Decode error: \(SensitiveDataRedactor.redact("\(error)"))")
            throw error
        }
    }

    /// Execute a request and return raw data
    func requestData(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        timeout: TimeInterval? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout ?? defaultTimeout

        for (key, value) in headers {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let netStart = ProcessInfo.processInfo.systemUptime
        let (data, response) = try await (timeout == nil ? session : longHoldSession).data(for: request)
        let netMs = Int((ProcessInfo.processInfo.systemUptime - netStart) * 1000)
        if netMs > 750 {
            StartupTimer.mark("SLOW net \(netMs)ms \(url.path) (\(data.count)B)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: data)
        }

        return data
    }

    // MARK: - Authentication

    /// Request a PIN code for authentication
    func requestPin() async throws -> (pinCode: String, pinId: Int) {
        let url = URL(string: "https://plex.tv/api/v2/pins")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.addValue(PlexAPI.clientIdentifier, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.addValue(PlexAPI.productName, forHTTPHeaderField: "X-Plex-Product")
        request.addValue(PlexAPI.platform, forHTTPHeaderField: "X-Plex-Platform")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 201 || httpResponse.statusCode == 200 else {
            throw PlexAPIError.authenticationFailed
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pinId = json["id"] as? Int,
              let pinCode = json["code"] as? String else {
            throw PlexAPIError.parsingError
        }

        return (pinCode, pinId)
    }

    /// Check if PIN has been authenticated
    func checkPinAuthentication(pinId: Int) async throws -> String? {
        let url = URL(string: "https://plex.tv/api/v2/pins/\(pinId)")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.addValue(PlexAPI.clientIdentifier, forHTTPHeaderField: "X-Plex-Client-Identifier")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse
        }

        if httpResponse.statusCode == 400 {
            throw PlexAPIError.authenticationFailed
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PlexAPIError.parsingError
        }

        // authToken will be nil if not yet authenticated
        return json["authToken"] as? String
    }

    // MARK: - Server Discovery

    /// Get list of available Plex servers for the authenticated user
    func getServers(authToken: String) async throws -> [PlexDevice] {
        // includeHttps=1 surfaces the https `plex.direct` connection URIs (valid
        // TLS cert, correct per-server subdomain hash); includeRelay=1 adds the
        // Plex Relay connection. WITHOUT these params the API only returns bare-IP
        // http URIs, so off-LAN clients get `http://<publicIP>:32400` (blocked by
        // ATS) with no working remote candidate and no relay fallback.
        let url = URL(string: "\(PlexAPI.baseUrl)/api/v2/resources?includeHttps=1&includeRelay=1")!

        let devices: [PlexDevice] = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        // Only Plex Media Servers. Each device's `machineIdentifier` is populated
        // at decode time from its `clientIdentifier` (the same value the old
        // pms/servers.xml fetch returned), so no separate round-trip is needed.
        return devices.filter(\.isServer)
    }

    // MARK: - Library Browsing

    /// Get all library sections (Movies, TV Shows, etc.)
    func getLibraries(serverURL: String, authToken: String, userId: Int? = nil) async throws -> [PlexLibrary] {
        guard let url = URL(string: "\(serverURL)/library/sections") else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexLibraryContainer = try await request(
            url,
            headers: plexHeaders(authToken: authToken, userId: userId)
        )

        return container.MediaContainer.Directory ?? []
    }

    /// Get all items in a library section
    func getLibraryItems(
        serverURL: String,
        authToken: String,
        sectionId: String,
        start: Int = 0,
        size: Int = 100,
        type: Int? = nil
    ) async throws -> [PlexMetadata] {
        guard var components = URLComponents(string: "\(serverURL)/library/sections/\(sectionId)/all") else {
            throw PlexAPIError.invalidURL
        }

        var queryItems = [
            URLQueryItem(name: "X-Plex-Container-Start", value: "\(start)"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(size)")
        ]
        if let type { queryItems.append(URLQueryItem(name: "type", value: "\(type)")) }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// Get library items with total count for pagination
    /// - Parameters:
    ///   - serverURL: The Plex server URL
    ///   - authToken: The authentication token
    ///   - sectionId: The library section ID
    ///   - start: Starting index for pagination
    ///   - size: Number of items to fetch
    ///   - sort: Sort parameter (e.g., "-addedAt", "titleSort", "-rating")
    /// - Returns: Tuple of (items, totalSize) where totalSize indicates total items in the library
    func getLibraryItemsWithTotal(
        serverURL: String,
        authToken: String,
        sectionId: String,
        start: Int = 0,
        size: Int = 100,
        sort: String? = nil,
        type: Int? = nil,
        includeGuids: Bool = false,
        filters: [URLQueryItem] = []
    ) async throws -> (items: [PlexMetadata], totalSize: Int?) {
        guard var components = URLComponents(string: "\(serverURL)/library/sections/\(sectionId)/all") else {
            throw PlexAPIError.invalidURL
        }

        var queryItems = [
            URLQueryItem(name: "X-Plex-Container-Start", value: "\(start)"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(size)")
        ]

        // Add sort parameter if specified
        if let sort = sort, !sort.isEmpty {
            queryItems.append(URLQueryItem(name: "sort", value: sort))
        }

        // Add type filter (e.g., 8=artist, 9=album, 10=track for music)
        if let type {
            queryItems.append(URLQueryItem(name: "type", value: "\(type)"))
        }

        // Plex omits the `Guid` array (external IDs like tmdb://, imdb://) from
        // the default summary response. Callers that need it for matching must
        // opt in.
        if includeGuids {
            queryItems.append(URLQueryItem(name: "includeGuids", value: "1"))
        }

        components.queryItems = queryItems + filters

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        let items = container.MediaContainer.Metadata ?? []
        let totalSize = container.MediaContainer.totalSize

        return (items, totalSize)
    }

    /// Per-first-character item counts for a library section, in title-sort
    /// order ("#" first, then the letters the library actually contains).
    /// Backs the library grid's alphabet bar. `unwatchedOnly` counts what
    /// the grid's Unwatched filter shows, so the offsets line up with it.
    func getLibraryFirstCharacters(
        serverURL: String,
        authToken: String,
        sectionId: String,
        unwatchedOnly: Bool = false
    ) async throws -> [PlexFirstCharacter] {
        let query = unwatchedOnly ? "?unwatched=1" : ""
        guard let url = URL(string: "\(serverURL)/library/sections/\(sectionId)/firstCharacter\(query)") else {
            throw PlexAPIError.invalidURL
        }
        let container: PlexFirstCharacterContainer = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )
        return container.MediaContainer.Directory ?? []
    }

    /// A library's genres, each with its ID in that library.
    func getGenres(
        serverURL: String,
        authToken: String,
        sectionId: String
    ) async throws -> [PlexGenre] {
        guard let url = URL(string: "\(serverURL)/library/sections/\(sectionId)/genre") else {
            throw PlexAPIError.invalidURL
        }
        let container: PlexGenreContainer = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )
        return container.MediaContainer.Directory ?? []
    }

    /// Get item metadata by rating key
    func getMetadata(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        includeGuids: Bool = false
    ) async throws -> PlexMetadata {
        // Plex omits the external-id `Guid` array (tmdb://, tvdb://, imdb://)
        // from the default metadata response. Callers that need it (e.g.
        // Insights TMDB-id resolution) must opt in.
        var urlString = "\(serverURL)/library/metadata/\(ratingKey)"
        if includeGuids {
            urlString += "?includeGuids=1"
        }
        guard let url = URL(string: urlString) else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        guard let item = container.MediaContainer.Metadata?.first else {
            throw PlexAPIError.notFound
        }

        return item
    }

    /// The server gave no answer in time, or a server error, rather than a refusal.
    private static func fileCheckStalled(_ error: Error) -> Bool {
        if case PlexAPIError.httpError(let status, _) = error { return status >= 500 }
        return (error as? URLError)?.code == .timedOut
    }

    /// Get full metadata including cast, crew, and extras
    func getFullMetadata(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws -> PlexMetadata {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "includeExtras", value: "1"),
            URLQueryItem(name: "includeOnDeck", value: "1"),
            URLQueryItem(name: "includeChapters", value: "1"),
            URLQueryItem(name: "includeRelated", value: "0"),
            URLQueryItem(name: "includeMarkers", value: "1"),
            URLQueryItem(name: "includeCollections", value: "1"),
            // Watchlist and Common Sense both key on the external tmdb:// guid,
            // and the Guid array is the only place a Plex-agent item carries one.
            URLQueryItem(name: "includeGuids", value: "1"),
            URLQueryItem(name: "includeReviews", value: "1")
        ]
        guard let uncheckedURL = components.url else {
            throw PlexAPIError.invalidURL
        }
        // Without it a version whose file was deleted looks playable.
        components.queryItems?.append(URLQueryItem(name: "checkFiles", value: "1"))
        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        // `checkFiles` waits on the disk, so a sleeping drive would hold the whole answer:
        // past 10 s the read goes without it.
        let headers = plexHeaders(authToken: authToken)
        let container: PlexMediaContainerWrapper
        do {
            container = try await request(url, headers: headers, timeout: 10)
        } catch where Self.fileCheckStalled(error) {
            container = try await request(uncheckedURL, headers: headers)
        }

        guard var item = container.MediaContainer.Metadata?.first else {
            throw PlexAPIError.notFound
        }

        // Copy library section info from container to item if not present
        if item.librarySectionID == nil {
            item.librarySectionID = container.MediaContainer.librarySectionID
        }
        if item.librarySectionTitle == nil {
            item.librarySectionTitle = container.MediaContainer.librarySectionTitle
        }

        return item
    }

    /// Find a library item the user owns by an external GUID (e.g. "imdb://tt123", "tmdb://456").
    /// Hits /library/all?guid= which matches across all library sections. Returns the first match,
    /// or nil if the user does not own it. Used to resolve watchlist items on cold launch without
    /// waiting on the bulk LibraryGUIDIndex.
    func findByGuid(
        serverURL: String,
        authToken: String,
        guid: String
    ) async throws -> PlexMetadata? {
        guard var components = URLComponents(string: "\(serverURL)/library/all") else {
            throw PlexAPIError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "guid", value: guid)]
        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }
        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )
        return container.MediaContainer.Metadata?.first
    }

    /// The hubs `/library/metadata/{rk}/related` returns, raw: at most one
    /// `collection.related.*` hub per library section, then people and
    /// similar-title hubs. The caller decides which hub feeds which row.
    /// `limit` is the per-hub `count`.
    func getRelatedItems(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        limit: Int = 12
    ) async throws -> [PlexHub] {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)/related") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "count", value: "\(limit)")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        // Items normally arrive inside the hubs, with the top-level Metadata
        // empty. When no hub holds any, fall back to the top-level Metadata as
        // one untitled hub.
        let mc = container.MediaContainer
        let hubs = mc.Hub ?? []
        if hubs.contains(where: { !($0.Metadata ?? []).isEmpty }) { return hubs }
        return [PlexHub(Metadata: mc.Metadata ?? [])]
    }

    /// Get extras (trailers, behind the scenes, etc.)
    func getExtras(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws -> [PlexExtra] {
        guard let url = URL(string: "\(serverURL)/library/metadata/\(ratingKey)/extras") else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexExtrasContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// The collection a `collection.related` hub points at. A title's
    /// Collection tag id (the hub key's `tagId`) is the collection's `index`,
    /// not its ratingKey. Scoped to the hub's section because same-named
    /// collections in Movies and TV share one tag: `/library/all?type=18&index=`
    /// returns both, movie first.
    func getCollection(
        serverURL: String,
        authToken: String,
        sectionId: String,
        tagId: String
    ) async throws -> PlexMetadata? {
        guard var components = URLComponents(string: "\(serverURL)/library/sections/\(sectionId)/all") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "type", value: "18"),
            URLQueryItem(name: "index", value: tagId)
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )
        return container.MediaContainer.Metadata?.first
    }

    /// Get children of an item (seasons for shows, episodes for seasons, albums for artists)
    func getChildren(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws -> [PlexMetadata] {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)/children") else {
            throw PlexAPIError.invalidURL
        }

        // Include markers for skip intro/credits functionality
        components.queryItems = [
            URLQueryItem(name: "includeMarkers", value: "1")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// Get all leaf items (all tracks for an artist, all episodes for a show)
    /// This traverses the entire hierarchy to get leaf nodes
    func getAllLeaves(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws -> [PlexMetadata] {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)/allLeaves") else {
            throw PlexAPIError.invalidURL
        }

        // Include markers for skip intro/credits functionality
        components.queryItems = [
            URLQueryItem(name: "includeMarkers", value: "1")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// Get albums for a specific artist using the library section endpoint with filters
    /// This is more reliable than using /children endpoint for artists
    /// - Parameter type: Plex content type (9 = album, 10 = track)
    func getAlbumsForArtist(
        serverURL: String,
        authToken: String,
        librarySectionId: Int,
        artistId: String
    ) async throws -> [PlexMetadata] {
        // type=9 is albums in Plex API
        guard var components = URLComponents(string: "\(serverURL)/library/sections/\(librarySectionId)/all") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "type", value: "9"),  // 9 = albums
            URLQueryItem(name: "artist.id", value: artistId)
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// Get tracks for a specific artist using the library section endpoint with filters
    func getTracksForArtist(
        serverURL: String,
        authToken: String,
        librarySectionId: Int,
        artistId: String
    ) async throws -> [PlexMetadata] {
        // type=10 is tracks in Plex API
        guard var components = URLComponents(string: "\(serverURL)/library/sections/\(librarySectionId)/all") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "type", value: "10"),  // 10 = tracks
            URLQueryItem(name: "artist.id", value: artistId)
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    // MARK: - Continue Watching / On Deck

    /// Get "On Deck" items (continue watching)
    func getOnDeck(serverURL: String, authToken: String) async throws -> [PlexMetadata] {
        guard let url = URL(string: "\(serverURL)/library/onDeck") else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    /// Get the dedicated "Continue Watching" hub. This matches what Plex's own apps
    /// display — it respects user dismissals and the SERVER's own library exclusion
    /// settings, unlike `/library/onDeck` (raw in-progress list) or the per-library
    /// hubs returned by `/hubs` (stale entries and duplicates).
    ///
    /// It is still an ACCOUNT-level endpoint: the response is one flat list
    /// spanning every library the server exposes, and it knows nothing about
    /// Rivulet's own hidden-library / shown-on-Home sets, which are client-side
    /// UserDefaults that are never sent to Plex. Callers that render this on
    /// Home must apply `PlexLibraryVisibilityFilter` themselves.
    func getContinueWatching(
        serverURL: String,
        authToken: String,
        userId: Int? = nil,
        count: Int = 50
    ) async throws -> PlexHub? {
        guard let url = Self.continueWatchingURL(serverURL: serverURL, count: count) else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken, userId: userId)
        )

        return container.MediaContainer.Hub?.first
    }

    /// The Continue Watching URL, unique per call. PMS 1.43.4 caches this
    /// response per URL and `Accept-Language`, and a removal does not clear
    /// it: with tvOS's `en-US,en;q=0.9` the server kept answering with an item
    /// removed two hours earlier, while the same request without the header,
    /// or with any extra query item, came back current. The 30s poll may be
    /// what keeps the entry alive. The `_` item makes every request miss that
    /// cache; PMS ignores it.
    static func continueWatchingURL(serverURL: String, count: Int, now: Date = Date()) -> URL? {
        guard var components = URLComponents(string: "\(serverURL)/hubs/continueWatching") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(count)"),
            URLQueryItem(name: "_", value: String(Int(now.timeIntervalSince1970 * 1000)))
        ]
        return components.url
    }

    /// Get recently added items
    /// - Parameter start: Pass 0 to make `limit` take effect. PMS ignores
    ///   `X-Plex-Container-Size` unless `X-Plex-Container-Start` is sent with
    ///   it: measured on PMS 1.43.4, size=1 alone returned all 50 items
    ///   (75KB), and start=0&size=1 returned one (1.7KB). Left optional so the
    ///   existing over-fetching callers keep the result set they were tuned
    ///   against.
    func getRecentlyAdded(
        serverURL: String,
        authToken: String,
        sectionId: String? = nil,
        start: Int? = nil,
        limit: Int = 20
    ) async throws -> [PlexMetadata] {
        var urlString = "\(serverURL)/library/recentlyAdded"
        if let section = sectionId {
            urlString = "\(serverURL)/library/sections/\(section)/recentlyAdded"
        }

        guard var components = URLComponents(string: urlString) else {
            throw PlexAPIError.invalidURL
        }

        var queryItems = [URLQueryItem(name: "X-Plex-Container-Size", value: "\(limit)")]
        if let start {
            queryItems.insert(URLQueryItem(name: "X-Plex-Container-Start", value: "\(start)"), at: 0)
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    // MARK: - Hubs (Home Screen Sections)

    /// Get home screen hubs (global recommendations)
    /// - Parameter count: Number of items per hub (default 24, Plex defaults to ~6)
    func getHubs(serverURL: String, authToken: String, userId: Int? = nil, count: Int = 24) async throws -> [PlexHub] {
        guard var components = URLComponents(string: "\(serverURL)/hubs") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "count", value: "\(count)")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken, userId: userId)
        )

        return container.MediaContainer.Hub ?? []
    }

    /// Get library-specific hubs (recommendations for a specific library section)
    /// Returns Continue Watching, Recently Added, Recently Released, etc. for that library
    /// - Parameter count: Number of items per hub (default 24, Plex defaults to ~6)
    func getLibraryHubs(serverURL: String, authToken: String, sectionId: String, userId: Int? = nil, count: Int = 24) async throws -> [PlexHub] {
        guard var components = URLComponents(string: "\(serverURL)/hubs/sections/\(sectionId)") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "count", value: "\(count)")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken, userId: userId)
        )

        return container.MediaContainer.Hub ?? []
    }

    /// URL for one page of a hub.
    ///
    /// The hub key's own query is kept and the paging parameters are appended.
    /// Many keys ARE their row's definition (`movie.recentlyadded.1` is
    /// `/library/sections/1/all?sort=addedAt:desc`, a genre row carries
    /// `unwatched=1&genre=80&audienceRating>=7.0`), so replacing the query
    /// pages the whole library in title order instead.
    ///
    /// Returns nil for `/hubs/items` without an identifier (Plex answers 404)
    /// or a key URLComponents cannot parse.
    nonisolated static func hubItemsURL(
        serverURL: String,
        hubKey: String,
        hubIdentifier: String?,
        start: Int,
        count: Int
    ) -> URL? {
        // The hubKey might be a full path like "/hubs/sections/1/continueWatching"
        // or just the section like "hub.movies.recentlyadded"
        let fullPath = hubKey.hasPrefix("/") ? "\(serverURL)\(hubKey)" : "\(serverURL)/\(hubKey)"
        guard var components = URLComponents(string: fullPath) else { return nil }

        // Start and Size go together: Plex ignores X-Plex-Container-Size unless
        // X-Plex-Container-Start comes with it.
        var queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "X-Plex-Container-Start", value: "\(start)"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(count)")
        ]

        // The /hubs/items endpoint requires an identifier parameter to specify which hub
        // Without it, Plex returns 404. See: https://plexapi.dev/api-reference/hubs/get-a-hubs-items
        if hubKey == "/hubs/items" || hubKey.hasSuffix("/hubs/items") {
            guard let hubIdentifier, !hubIdentifier.isEmpty else { return nil }
            queryItems.append(URLQueryItem(name: "identifier", value: hubIdentifier))
        }

        components.queryItems = queryItems
        return components.url
    }

    /// Get more items from a hub using its key (for pagination/infinite scroll)
    /// - Parameters:
    ///   - hubKey: The hub's key path (e.g., "/hubs/sections/1/continueWatching")
    ///   - hubIdentifier: The hub's identifier (e.g., "home.movies.recent") - required when hubKey is "/hubs/items"
    ///   - start: Starting index for pagination
    ///   - count: Number of items to fetch
    /// - Returns: The page's items and the hub's total under its own query
    ///   (`totalSize`, or the page's `size` when the server sends no total).
    ///   `loadMoreIfNeeded` ends the row once it has loaded that many.
    func getHubItems(
        serverURL: String,
        authToken: String,
        hubKey: String,
        hubIdentifier: String? = nil,
        start: Int = 0,
        count: Int = 24
    ) async throws -> (items: [PlexMetadata], totalSize: Int?) {
        guard let url = Self.hubItemsURL(
            serverURL: serverURL,
            hubKey: hubKey,
            hubIdentifier: hubIdentifier,
            start: start,
            count: count
        ) else {
            // Two cases reach here: /hubs/items without an identifier (Plex
            // answers 404) and a key URLComponents cannot parse. Neither can
            // ever page, so this returns an empty page and the caller ends the
            // row, where an unparseable key used to throw.
            AppLog.plexNetwork.warning("Cannot build a page URL for this hub")
            return (items: [], totalSize: nil)
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        let items = container.MediaContainer.Metadata ?? []
        let totalSize = container.MediaContainer.totalSize ?? container.MediaContainer.size

        return (items, totalSize)
    }

    // MARK: - Progress Reporting

    /// Report playback progress to Plex. `sessionIdentifier` ties the timeline to a
    /// direct-play session (#423). Returns the server's reason when it has ended the session.
    @discardableResult
    func reportProgress(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        timeMs: Int,
        state: String = "playing",
        duration: Int? = nil,
        sessionIdentifier: String? = nil,
        extraQuery: [URLQueryItem] = []
    ) async throws -> String? {
        guard var components = URLComponents(string: "\(serverURL)/:/timeline") else {
            throw PlexAPIError.invalidURL
        }

        var queryItems = [
            URLQueryItem(name: "key", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "ratingKey", value: ratingKey),
            URLQueryItem(name: "time", value: "\(timeMs)"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library")
        ]

        if let dur = duration {
            queryItems.append(URLQueryItem(name: "duration", value: "\(dur)"))
        }
        if let sessionIdentifier {
            queryItems.append(URLQueryItem(name: "X-Plex-Session-Identifier", value: sessionIdentifier))
        }
        queryItems += extraQuery

        components.queryItems = queryItems

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw PlexAPIError.invalidResponse
        }
        return Self.timelineTermination(in: data)
    }

    /// The timeline reply carries `terminationCode` / `terminationText` once the
    /// server has ended the session (dashboard Stop, paused too long).
    nonisolated static func timelineTermination(in data: Data) -> String? {
        guard let container = try? JSONDecoder().decode(TimelineReply.self, from: data).MediaContainer,
              container.terminationCode != nil || container.terminationText != nil else { return nil }
        let text = container.terminationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Your Plex server stopped this stream." : text
    }

    nonisolated private struct TimelineReply: Decodable {
        nonisolated struct Container: Decodable {
            let terminationCode: Int?
            let terminationText: String?
        }
        let MediaContainer: Container
    }

    /// Opens a direct-play session on the server's dashboard with a decision call, so
    /// the play shows its bandwidth and can be stopped there (#423).
    /// Returns true when the server refuses direct play over a remote connection: that is its own
    /// rule (a remote stream or bandwidth limit), so the file would only fail. On the LAN a refusal
    /// is never acted on: Plex then gives rules for clients that can't pick tracks ("Selected audio
    /// stream is not the first audio stream"), which the engine doesn't share.
    @discardableResult
    func openDirectPlaySession(serverURL: String, authToken: String, ratingKey: String,
                               mediaIndex: Int, sessionIdentifier: String) async -> Bool {
        guard var components = URLComponents(string: "\(serverURL)/video/:/transcode/universal/decision") else { return false }
        components.queryItems = [
            URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "mediaIndex", value: String(mediaIndex)),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "protocol", value: "http"),
            URLQueryItem(name: "directPlay", value: "1"),
            URLQueryItem(name: "directStream", value: "0"),
            URLQueryItem(name: "X-Plex-Client-Profile-Name", value: "Generic"),
            // Subtitles too: without them a file with a selected subtitle is refused.
            URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: [
                "add-direct-play-profile(type=videoProfile&protocol=http&container=*&videoCodec=*&audioCodec=*&subtitleCodec=*)",
                "add-direct-play-profile(type=subtitleProfile&container=*&subtitleCodec=*)",
                "add-settings(DirectPlayStreamSelection=true)"
            ].joined(separator: "+")),
            URLQueryItem(name: "X-Plex-Session-Identifier", value: sessionIdentifier)
        ]
        guard let url = PlexLiveTVChannel.finalizedLiveURL(components) else { return false }
        var headers = plexHeaders(authToken: authToken)
        headers["X-Plex-Session-Identifier"] = sessionIdentifier
        headers["Accept"] = "application/json"
        guard let data = try? await requestData(url, method: "GET", headers: headers),
              Self.refusesDirectPlay(data) else { return false }
        AppLog.plexNetwork.notice("Direct-play decision refused: \(Self.directPlayDecisionText(data) ?? "no reason given", privacy: .public)")
        return ServerLocation.classify(serverURL) != .local
    }

    /// The server's reason for its decision, for the log.
    nonisolated static func directPlayDecisionText(_ data: Data) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = body["MediaContainer"] as? [String: Any] else { return nil }
        let general = container["generalDecisionText"] as? String
        let direct = container["directPlayDecisionText"] as? String
        return container["directPlayDecisionCode"] as? Int == 1000 ? general : direct ?? general
    }

    /// Measured on PMS 1.43.5: an allowed decision carries `generalDecisionCode` 1000. A remote
    /// bandwidth limit answers 2000 while `directPlayDecisionCode` still says 1000, so read the general code.
    nonisolated static func refusesDirectPlay(_ data: Data) -> Bool {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = body["MediaContainer"] as? [String: Any],
              let code = container["generalDecisionCode"] as? Int ?? container["directPlayDecisionCode"] as? Int
        else { return false }
        return code != 1000
    }

    /// Mark item as watched
    func markWatched(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws {
        guard var components = URLComponents(string: "\(serverURL)/:/scrobble") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "key", value: ratingKey),
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            if let httpResponse = response as? HTTPURLResponse {
                throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: nil)
            }
            throw PlexAPIError.invalidResponse
        }

    }

    /// Mark item as unwatched
    func markUnwatched(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws {
        guard var components = URLComponents(string: "\(serverURL)/:/unscrobble") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "key", value: ratingKey),
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            if let httpResponse = response as? HTTPURLResponse {
                throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: nil)
            }
            throw PlexAPIError.invalidResponse
        }

    }

    /// Set user rating for an item (0-10 scale, where 10 = 5 stars)
    /// Pass nil to remove the rating
    func setRating(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        rating: Int?
    ) async throws {
        guard var components = URLComponents(string: "\(serverURL)/:/rate") else {
            throw PlexAPIError.invalidURL
        }

        var queryItems = [
            URLQueryItem(name: "key", value: ratingKey),
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library")
        ]

        if let rating = rating {
            queryItems.append(URLQueryItem(name: "rating", value: String(rating)))
        } else {
            queryItems.append(URLQueryItem(name: "rating", value: "-1"))
        }

        components.queryItems = queryItems

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            if let httpResponse = response as? HTTPURLResponse {
                throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: nil)
            }
            throw PlexAPIError.invalidResponse
        }

    }

    /// Refresh metadata for an item (re-fetch from metadata agents)
    func refreshMetadata(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws {
        guard let url = URL(string: "\(serverURL)/library/metadata/\(ratingKey)/refresh") else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"

        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let before = try? await getMetadata(serverURL: serverURL, authToken: authToken, ratingKey: ratingKey).updatedAt
        let (_, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw PlexAPIError.invalidResponse
        }
        // The server refreshes after answering (about 3 s measured): wait for
        // the item's updatedAt to move, so a repaint shows the new metadata.
        for _ in 0..<15 {
            try await Task.sleep(for: .seconds(2))
            let now = try? await getMetadata(serverURL: serverURL, authToken: authToken, ratingKey: ratingKey).updatedAt
            if now != before { return }
        }
    }

    /// Subtitles the server's agents (OpenSubtitles) offer for an item, best first.
    /// `language` must be ISO 639-1: PMS 1.43.4 answers 500 for "eng".
    func searchSubtitles(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        language: String
    ) async throws -> [PlexStream] {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)/subtitles") else {
            throw PlexAPIError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "language", value: language)]
        guard let url = components.url else { throw PlexAPIError.invalidURL }
        let container: PlexStreamListWrapper = try await request(url, headers: plexHeaders(authToken: authToken))
        return container.MediaContainer.Stream ?? []
    }

    /// Whether `authToken` administers the server: `/accounts` answers 200 for the
    /// owner and 401 otherwise.
    func canAdministerServer(serverURL: String, authToken: String) async -> Bool {
        guard let url = URL(string: "\(serverURL)/accounts?X-Plex-Container-Start=0&X-Plex-Container-Size=1") else {
            return false
        }
        var request = URLRequest(url: url)
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Saves a search result next to the media. PMS answers at once and lists
    /// the new stream (under a new id) about two seconds later.
    func downloadSubtitle(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        resultKey: String
    ) async throws {
        guard var components = URLComponents(string: "\(serverURL)/library/metadata/\(ratingKey)/subtitles") else {
            throw PlexAPIError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "key", value: resultKey)]
        guard let url = components.url else { throw PlexAPIError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }
        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw PlexAPIError.invalidResponse
        }
    }

    /// Remove item from the Continue Watching hub without touching its
    /// watch state (progress/viewCount stay intact — the item is only
    /// hidden from the hub, matching official Plex clients).
    func removeFromContinueWatching(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws {
        guard var components = URLComponents(string: "\(serverURL)/actions/removeFromContinueWatching") else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "ratingKey", value: ratingKey)
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            if let httpResponse = response as? HTTPURLResponse {
                throw PlexAPIError.httpError(statusCode: httpResponse.statusCode, data: nil)
            }
            throw PlexAPIError.invalidResponse
        }
    }

    // MARK: - Streaming URLs
    
    /// Playback strategy - ordered by preference
    enum PlaybackStrategy: String, CaseIterable {
        case directPlay = "Direct Play"          // Play file directly, no processing
        case directStream = "Direct Stream"      // Remux container only, no transcoding
        case hlsTranscode = "HLS Transcode"      // Full transcode to HLS
        
        var next: PlaybackStrategy? {
            switch self {
            case .directPlay: return .directStream
            case .directStream: return .hlsTranscode
            case .hlsTranscode: return nil
            }
        }
    }

    /// Build streaming URL for the given strategy
    /// - Parameter container: The file container format (mp4, mkv, etc.) to determine direct play eligibility
    /// - Parameter isAudio: If true, uses music transcode endpoints instead of video
    func buildStreamURL(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        partKey: String? = nil,
        container: String? = nil,
        strategy: PlaybackStrategy = .directPlay,
        offsetMs: Int = 0,
        isAudio: Bool = false
    ) -> URL? {
        switch strategy {
        case .directPlay:
            // Apple TV can only direct play MP4/MOV/M4V containers
            // MKV, AVI, etc. require remuxing even if codecs are compatible
            // Audio files are generally always direct-playable
            let directPlayableContainers = ["mp4", "m4v", "mov", "mp3", "flac", "m4a", "aac", "ogg", "wav", "aiff"]
            let containerLower = container?.lowercased() ?? ""

            if !directPlayableContainers.contains(containerLower) && !containerLower.isEmpty && !isAudio {
                return nil  // Signal to try next strategy
            }
            return buildDirectPlayURL(serverURL: serverURL, authToken: authToken, partKey: partKey, ratingKey: ratingKey)
        case .directStream:
            return buildDirectStreamURL(serverURL: serverURL, authToken: authToken, ratingKey: ratingKey, offsetMs: offsetMs, isAudio: isAudio)
        case .hlsTranscode:
            return buildHLSTranscodeURL(serverURL: serverURL, authToken: authToken, ratingKey: ratingKey, offsetMs: offsetMs, isAudio: isAudio)
        }
    }
    
    /// Direct play - stream the file as-is (most efficient)
    /// Apple TV supports: H.264, HEVC (4K), AAC, AC3, E-AC3, and most common containers
    private func buildDirectPlayURL(
        serverURL: String,
        authToken: String,
        partKey: String?,
        ratingKey: String
    ) -> URL? {
        // Use the part key if available, otherwise construct from rating key
        let path = partKey ?? "/library/parts/\(ratingKey)/file"

        guard var components = URLComponents(string: "\(serverURL)\(path)") else {
            return nil
        }

        // Preserve existing query items (e.g., IVA trailer quality params like fmt=4&bitrate=5000)
        var existingItems = components.queryItems ?? []
        existingItems.append(contentsOf: [
            URLQueryItem(name: "X-Plex-Token", value: authToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
            URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
            URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName)
        ])
        components.queryItems = existingItems

        return components.url
    }

    /// Build a direct-play URL for Rivulet's raw-file path.
    /// This preserves the original bitstreams and keeps startup work on the client side.
    func buildPlaybackDirectPlayURL(
        serverURL: String,
        authToken: String,
        partKey: String
    ) -> URL? {
        guard var components = URLComponents(string: "\(serverURL)\(partKey)") else {
            return nil
        }

        // Preserve existing query items, exactly as buildDirectPlayURL above
        // does. A part key can carry its own parameters (IVA extras arrive as
        // .../video.mp4?fmt=4&bitrate=5000); ASSIGNING queryItems here instead
        // of appending silently dropped them.
        var existingItems = components.queryItems ?? []
        existingItems.append(contentsOf: [
            URLQueryItem(name: "X-Plex-Token", value: authToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
            URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
            URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
            URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName)
        ])
        components.queryItems = existingItems

        return components.url
    }
    
    /// Direct stream - remux container only, copy video stream
    /// Only transcodes audio if incompatible (like DTS → AAC)
    /// Video is passed through unchanged (no re-encoding)
    /// - Parameter isAudio: If true, uses the music transcode endpoint instead of video
    func buildDirectStreamURL(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        offsetMs: Int = 0,
        isAudio: Bool = false
    ) -> URL? {
        // Use appropriate endpoint for video vs audio
        let endpoint = isAudio ? "/music/:/transcode/universal/start.m3u8" : "/video/:/transcode/universal/start.m3u8"
        guard var components = URLComponents(string: "\(serverURL)\(endpoint)") else {
            return nil
        }

        let sessionId = UUID().uuidString

        if isAudio {
            // Audio-specific client profile
            let audioProfile = [
                "add-direct-stream-profile(type=musicProfile&audioCodec=mp3&container=mp3)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=flac&container=flac)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=aac&container=mp4)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=alac&container=mp4)",
                "add-transcode-target(type=musicProfile&context=streaming&protocol=hls&container=mpegts&audioCodec=aac)",
            ].joined(separator: "+")

            components.queryItems = [
                // Authentication
                URLQueryItem(name: "X-Plex-Token", value: authToken),
                URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
                URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
                URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
                URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName),

                // Audio client profile
                URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: audioProfile),

                // Media reference
                URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
                URLQueryItem(name: "mediaIndex", value: "0"),
                URLQueryItem(name: "partIndex", value: "0"),
                URLQueryItem(name: "offset", value: "\(offsetMs / 1000)"),

                // Audio streaming settings
                URLQueryItem(name: "protocol", value: "hls"),
                URLQueryItem(name: "directPlay", value: "0"),
                URLQueryItem(name: "directStream", value: "1"),
                URLQueryItem(name: "directStreamAudio", value: "1"),

                // Audio codec preferences
                URLQueryItem(name: "audioCodec", value: "aac,mp3,flac,alac"),
                URLQueryItem(name: "audioBitrate", value: "320"),
                URLQueryItem(name: "audioChannels", value: "2"),

                // Context
                URLQueryItem(name: "context", value: "streaming"),
                URLQueryItem(name: "location", value: "lan"),
                URLQueryItem(name: "session", value: sessionId),
                URLQueryItem(name: "hasMDE", value: "1")
            ]

        } else {
            // Video client profile (original code)
            let clientProfile = [
                "add-direct-stream-profile(type=videoProfile&videoCodec=h264&container=mp4)",
                "add-direct-stream-profile(type=videoProfile&videoCodec=h264&container=mpegts)",
                "add-direct-stream-profile(type=videoProfile&videoCodec=hevc&container=mp4)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=aac&container=mp4)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=ac3&container=mp4)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=eac3&container=mp4)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=aac&container=mpegts)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=ac3&container=mpegts)",
                "add-direct-stream-profile(type=musicProfile&audioCodec=eac3&container=mpegts)",
                "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=h264&audioCodec=aac,ac3,eac3)",
                "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=hevc&audioCodec=aac,ac3,eac3)",
                "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mpegts&videoCodec=h264&audioCodec=aac,ac3,eac3)",
            ].joined(separator: "+")

            components.queryItems = [
                // Authentication
                URLQueryItem(name: "X-Plex-Token", value: authToken),
                URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
                URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
                URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
                URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName),

                // CRITICAL: Client profile tells Plex what we support for direct streaming
                URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: clientProfile),

                // Media reference
                URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
                URLQueryItem(name: "mediaIndex", value: "0"),
                URLQueryItem(name: "partIndex", value: "0"),
                URLQueryItem(name: "offset", value: "\(offsetMs / 1000)"),

                // CRITICAL: Direct stream settings for video passthrough
                URLQueryItem(name: "protocol", value: "hls"),
                URLQueryItem(name: "container", value: "mp4"),
                URLQueryItem(name: "segmentFormat", value: "mp4"),
                URLQueryItem(name: "directPlay", value: "0"),
                URLQueryItem(name: "directStream", value: "1"),
                URLQueryItem(name: "directStreamAudio", value: "1"),
                URLQueryItem(name: "fastSeek", value: "1"),

                // Video settings
                URLQueryItem(name: "videoCodec", value: "h264,hevc"),
                URLQueryItem(name: "videoQuality", value: "100"),
                URLQueryItem(name: "videoResolution", value: "4096x2160"),
                URLQueryItem(name: "maxVideoBitrate", value: "200000"),

                // Audio
                URLQueryItem(name: "audioCodec", value: "aac,ac3,eac3"),
                URLQueryItem(name: "audioBitrate", value: "640"),
                URLQueryItem(name: "audioChannels", value: "8"),

                // Subtitles
                URLQueryItem(name: "subtitles", value: "auto"),
                URLQueryItem(name: "subtitleSize", value: "100"),

                // Context
                URLQueryItem(name: "context", value: "streaming"),
                URLQueryItem(name: "location", value: "lan"),
                URLQueryItem(name: "session", value: sessionId),
                URLQueryItem(name: "autoAdjustQuality", value: "0"),
                URLQueryItem(name: "hasMDE", value: "1")
            ]

        }

        return components.url
    }

    /// HLS transcode - full transcode to H.264/AAC HLS stream
    /// Use as fallback when direct play/stream fails
    /// - Parameter isAudio: If true, uses the music transcode endpoint instead of video
    func buildHLSTranscodeURL(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        offsetMs: Int = 0,
        isAudio: Bool = false
    ) -> URL? {
        // Use appropriate endpoint for video vs audio
        let endpoint = isAudio ? "/music/:/transcode/universal/start.m3u8" : "/video/:/transcode/universal/start.m3u8"
        guard var components = URLComponents(string: "\(serverURL)\(endpoint)") else {
            return nil
        }

        let sessionId = UUID().uuidString

        components.queryItems = [
            // Authentication
            URLQueryItem(name: "X-Plex-Token", value: authToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
            URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
            URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
            URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName),

            // Media reference
            URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "mediaIndex", value: "0"),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "offset", value: "\(offsetMs / 1000)"),

            // Force transcode to H264/AAC for maximum compatibility
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "fastSeek", value: "1"),
            URLQueryItem(name: "directPlay", value: "0"),
            URLQueryItem(name: "directStream", value: "0"),
            URLQueryItem(name: "directStreamAudio", value: "0"),

            // Video settings - H264 high profile
            URLQueryItem(name: "videoCodec", value: "h264"),
            URLQueryItem(name: "videoResolution", value: "1920x1080"),
            URLQueryItem(name: "maxVideoBitrate", value: "20000"),
            URLQueryItem(name: "videoQuality", value: "100"),
            URLQueryItem(name: "h264Level", value: "42"),
            URLQueryItem(name: "h264Profile", value: "high"),

            // Audio settings - AAC 5.1
            URLQueryItem(name: "audioCodec", value: "aac"),
            URLQueryItem(name: "audioBitrate", value: "384"),
            URLQueryItem(name: "audioChannels", value: "6"),
            URLQueryItem(name: "audioBoost", value: "100"),

            // Disable subtitles to simplify transcode
            URLQueryItem(name: "subtitles", value: "none"),
            URLQueryItem(name: "subtitleSize", value: "100"),
            URLQueryItem(name: "addDebugOverlay", value: "0"),

            // Context
            URLQueryItem(name: "context", value: "streaming"),
            URLQueryItem(name: "location", value: "lan"),

            // Session
            URLQueryItem(name: "session", value: sessionId),
            
            // Additional params for stability
            URLQueryItem(name: "autoAdjustQuality", value: "0"),
            URLQueryItem(name: "hasMDE", value: "1")
        ]

        return components.url
    }

    /// Build an HLS playback URL with direct stream (remux only, no transcoding)
    /// This preserves video/audio codecs including Dolby Vision while providing HLS format
    /// Returns both the URL and required HTTP headers (Plex HLS requires auth in headers, not query params)
    /// - Parameter hasHDR: Whether content has HDR (HDR10/HDR10+/HLG/DV) - adds useDoviCodecs=1 for proper TV mode switching
    /// - Parameter useDolbyVision: Whether to include DV enhancement layers (useDoviCodecs=1). Set to false to get HDR10 base layer only.
    /// - Parameter forceVideoTranscode: Force video transcoding (not just remux) to get Apple-compatible codec tags. Required for MKV+DV.
    /// - Parameter allowAudioDirectStream: Allow server to pass-through audio (AAC/AC3/EAC3). False forces AAC transcode for DTS/TrueHD safety.
    func buildHLSDirectPlayURL(
        serverURL: String,
        authToken: String,
        ratingKey: String,
        mediaIndex: Int = 0,
        offsetMs: Int = 0,
        hasHDR: Bool = false,
        useDolbyVision: Bool = true,
        forceVideoTranscode: Bool = false,
        allowAudioDirectStream: Bool = true,
        step: QualityStep? = nil
    ) -> (url: URL, headers: [String: String])? {
        // Request an HLS remux that keeps the HEVC/Dolby Vision bitstream intact
        // tvOS requires fMP4/CMAF segments for Dolby Vision profiles 5/8
        let endpoint = "/video/:/transcode/universal/start.m3u8"
        guard var components = URLComponents(string: "\(serverURL)\(endpoint)") else {
            return nil
        }

        let sessionId = UUID().uuidString

        // A relay-tunneled server (PlexRelay) refuses raw part fetches above
        // its remote-bitrate policy and cannot sustain original-bitrate
        // streams, so the session must be a real transcode capped at 1.5 Mbps
        // 480p (the rung stock Plex converts relay items to). A user request
        // that already forces transcode composes with this; the cap only ever
        // tightens the request, never loosens one.
        let relayCapped = PlexRelay.isRelayURL(serverURL)
        // A quality step caps the same way; relay clamps it to the relay rung.
        let cap: QualityStep? = relayCapped
            ? (step.map { $0.kbps < QualityStep.relay.kbps ? $0 : .relay } ?? .relay)
            : step
        let effectiveForceTranscode = forceVideoTranscode || cap != nil
        // Audio is transcoded only on low steps, where a passed-through track would eat the budget.
        let lowCap = cap.map { $0.kbps < 4000 } ?? false
        let transcodeAudio = !allowAudioDirectStream || lowCap

         // Match official Plex tvOS behavior for DV by using the "Plex Apple TV" profile name.
         // Stick with "Generic" for non-DV to keep our custom extra profile.
         // forceVideoTranscode disables DV — transcoded output cannot preserve it,
         // so the DV profile name would mislead the server. A cap
         // transcodes for the same reason, so it disables DV the same way.
         let effectiveUseDolbyVision = effectiveForceTranscode ? false : useDolbyVision
         let clientProfileName = effectiveUseDolbyVision ? "Plex Apple TV" : "Generic"

        // Match the official Plex tvOS profile so the server returns Apple decoder-friendly streams.
        // Keep our explicit limitations (dvhe/hev1 remap) to ensure compatible codec tags.
        var clientProfileClauses = [
            // Direct play profiles - tells the server what formats we can preserve in the HLS remux path
            "add-direct-play-profile(type=videoProfile&protocol=http&container=mp4,mov&videoCodec=h264,hevc&audioCodec=aac,ac3,eac3&subtitleCodec=mov_text,tx3g,ttxt,text,webvtt)",
            "add-direct-play-profile(type=musicProfile&protocol=http&container=flac&audioCodec=flac)",
            "add-direct-play-profile(type=musicProfile&protocol=http&container=mp4&audioCodec=alac)",

            // Transcode targets - tells server how to transcode incompatible content
            // IMPORTANT: exclude flac here so Plex transcodes audio to AAC/AC3/EAC3 for DV HLS
            // segmentContainer=mp4 forces CMAF/fMP4 segments instead of TS (required for DV on tvOS)
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&segmentContainer=mp4&videoCodec=h264,hevc&audioCodec=aac,ac3,eac3&replace=true)",
            "add-transcode-target(type=subtitleProfile&context=streaming&protocol=hls&container=webvtt&subtitleCodec=webvtt)",
            "add-transcode-target(type=musicProfile&context=streaming&protocol=hls&container=mpegts&audioCodec=aac)",

            // Limitations - tells server about codec/format restrictions
            "add-limitation(scope=videoAudioCodec&scopeName=*&type=upperBound&name=audio.channels&value=8&replace=true)",
            // Block dvhe/hev1 for direct play only - forces server to remux to dvh1/hvc1 for HLS
            // With onlyDirectPlay=true: Server remuxes dvhe→dvh1 (preserves DV)
            // Without it: Server may transcode HEVC→H.264 (loses DV)
            "add-limitation(scope=videoCodec&scopeName=*&type=notMatch&name=video.codecID&value=dvhe&onlyDirectPlay=true)",
            "add-limitation(scope=videoCodec&scopeName=*&type=notMatch&name=video.codecID&value=hev1&onlyDirectPlay=true)",
            "add-limitation(scope=videoCodec&scopeName=*&type=upperBound&name=video.width&value=4096&replace=true)",
            "add-limitation(scope=videoCodec&scopeName=*&type=upperBound&name=video.height&value=2160&replace=true)"
        ]
        if let cap {
            // Belt and braces with the maxVideoBitrate query param: the MDE
            // bitrate limitation keeps the decision inside the cap
            // even where a profile clause and a query param disagree.
            clientProfileClauses.append(
                "add-limitation(scope=videoCodec&scopeName=*&type=upperBound&name=video.bitrate&value=\(cap.kbps)&replace=true)")
        }
        let clientProfile = clientProfileClauses.joined(separator: "+")

        // Plex HLS requires auth in HTTP headers, not query params
        // Without these headers, endpoint returns 400 Bad Request
        var headers = plexHeaders(authToken: authToken)
        headers["X-Plex-Client-Profile-Extra"] = clientProfile
        headers["X-Plex-Client-Profile-Name"] = clientProfileName

        // URL query params (no auth here - must be in headers)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "X-Plex-Client-Profile-Name", value: clientProfileName),
            URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "mediaIndex", value: "\(mediaIndex)"),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "offset", value: "\(offsetMs / 1000)"),
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "container", value: "mp4"),
            URLQueryItem(name: "segmentFormat", value: "mp4"),
            URLQueryItem(name: "segmentContainer", value: "mp4"),  // Force CMAF/fMP4 segments (required for DV on tvOS)
            // Never 1: PMS then decides on direct play and refuses this session with 400 (measured on 1.43.5).
            // directStream=1 copies the video, Dolby Vision included; forceVideoTranscode turns that off too.
            URLQueryItem(name: "directPlay", value: "0"),
            URLQueryItem(name: "directStream", value: effectiveForceTranscode ? "0" : "1"),
            // directStreamAudio controls whether Plex passes through compatible audio or transcodes it
            // When allowAudioDirectStream=false (e.g., AirPlay/HomePod with multichannel AAC), force transcode
            // HomePod supports Dolby Digital surround (EAC3/AC3) but NOT multichannel AAC
            // Note: segmentContainer=mp4 ensures fMP4 segments regardless of this setting
            // A low cap also forces audio transcode: a passed-through
            // lossless track can exceed the whole budget on its own.
            URLQueryItem(name: "directStreamAudio", value: transcodeAudio ? "0" : "1"),
            URLQueryItem(name: "fastSeek", value: "1"),
            // forceVideoTranscode caps the target at h264 only — h264 is the most universally
            // compatible codec and is what we want when transcoding from a non-Apple-decodable
            // source. The default keeps both for direct-play / remux-only requests.
            URLQueryItem(name: "videoCodec", value: effectiveForceTranscode ? "h264" : "h264,hevc"),
            URLQueryItem(name: "videoResolution", value: cap?.videoResolution ?? "4096x2160"),
            URLQueryItem(name: "videoQuality", value: "100"),
            URLQueryItem(name: "segmentDuration", value: "6"),
            // EAC3 preferred for surround (HomePod compatible), AAC for stereo fallback
            URLQueryItem(name: "audioCodec", value: transcodeAudio ? "eac3,ac3,aac" : "aac,eac3,ac3"),
            URLQueryItem(name: "audioBitrate", value: lowCap ? "320" : "1024"),
            URLQueryItem(name: "audioChannels", value: "8"),
            URLQueryItem(name: "subtitles", value: "auto"),
            URLQueryItem(name: "subtitleSize", value: "100"),
            URLQueryItem(name: "context", value: "streaming"),
            URLQueryItem(name: "location", value: "lan"),
            URLQueryItem(name: "session", value: sessionId),
            URLQueryItem(name: "autoAdjustQuality", value: "0"),
            URLQueryItem(name: "hasMDE", value: "1"),
            // Keyframe playlist improves seeking accuracy in HLS streams
            URLQueryItem(name: "includeKeyframePlaylist", value: "1")
        ]

        if let cap {
            // On relay this is the 480p rung stock Plex converts relay items to. Without
            // it the tunnel serves a stream it cannot sustain, or refuses the request.
            items.append(URLQueryItem(name: "maxVideoBitrate", value: "\(cap.kbps)"))
        }

        items.append(URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: clientProfile))

        components.queryItems = items

        // Add HDR-related parameters for proper DV remuxing and codec signaling.
        // useDoviCodecs=1 ensures Plex preserves Dolby Vision metadata in the HLS output.
        if hasHDR && effectiveUseDolbyVision {
            components.queryItems?.append(URLQueryItem(name: "useDoviCodecs", value: "1"))
            components.queryItems?.append(URLQueryItem(name: "includeCodecs", value: "1"))
        }

        let hdrLabel = effectiveUseDolbyVision ? "Dolby Vision" : "HDR/SDR"
        let capLabel = cap.map { " with cap \($0.label)" } ?? ""
        AppLog.plexNetwork.debug("Using \(clientProfileName) profile for \(hdrLabel)\(capLabel) (session: \(sessionId))")

        guard let url = components.url else { return nil }
        return (url, headers)
    }

    /// Set the preferred audio stream on a media part.
    /// Plex reads this preference when starting a new transcode session.
    /// Must be called BEFORE starting the transcode for the selection to take effect.
    func setSelectedAudioStream(
        serverURL: String,
        authToken: String,
        partId: Int,
        audioStreamID: Int
    ) async {
        guard var components = URLComponents(string: "\(serverURL)/library/parts/\(partId)") else {
            AppLog.plexNetwork.error("Failed to build audio stream selection URL")
            return
        }
        components.queryItems = [
            URLQueryItem(name: "audioStreamID", value: "\(audioStreamID)"),
            URLQueryItem(name: "X-Plex-Token", value: authToken)
        ]
        guard let url = components.url else {
            AppLog.plexNetwork.error("Failed to build audio stream selection URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"

        do {
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.plexNetwork.info("Set audio stream \(audioStreamID) on part \(partId): HTTP \(status)")
        } catch {
            AppLog.plexNetwork.error("Failed to set audio stream: \(error.localizedDescription)")
        }
    }

    /// Set the preferred subtitle stream on a media part. Pass `0` for
    /// `subtitleStreamID` to disable subtitles. Plex persists this
    /// per-user-per-part, so it survives across plays from any client.
    func setSelectedSubtitleStream(
        serverURL: String,
        authToken: String,
        partId: Int,
        subtitleStreamID: Int
    ) async {
        guard var components = URLComponents(string: "\(serverURL)/library/parts/\(partId)") else {
            AppLog.plexNetwork.error("Failed to build subtitle stream selection URL")
            return
        }
        components.queryItems = [
            URLQueryItem(name: "subtitleStreamID", value: "\(subtitleStreamID)"),
            URLQueryItem(name: "X-Plex-Token", value: authToken)
        ]
        guard let url = components.url else {
            AppLog.plexNetwork.error("Failed to build subtitle stream selection URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"

        do {
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.plexNetwork.info("Set subtitle stream \(subtitleStreamID) on part \(partId): HTTP \(status)")
        } catch {
            AppLog.plexNetwork.error("Failed to set subtitle stream: \(error.localizedDescription)")
        }
    }

    /// Opens a transcode session with a `/decision` request carrying the same parameters.
    /// PMS can answer `start.m3u8` with 400 (measured on 1.43.4) or start a session that never
    /// muxes until a decision has run, so call this before the first playlist fetch.
    func startTranscodeDecision(hlsURL: URL, headers: [String: String]) async {
        let startPath = "/video/:/transcode/universal/start.m3u8"
        guard var components = URLComponents(url: hlsURL, resolvingAgainstBaseURL: false),
              components.path.hasSuffix(startPath) else { return }
        components.path = components.path.replacingOccurrences(of: startPath, with: "/video/:/transcode/universal/decision")
        guard let decisionURL = components.url else { return }

        var request = URLRequest(url: decisionURL, timeoutInterval: 15)
        for (key, value) in headers {
            request.addValue(value, forHTTPHeaderField: key)
        }
        do {
            let (_, response) = try await session.data(for: request)
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                AppLog.plexNetwork.warning("Transcode decision returned HTTP \(status)")
            }
        } catch {
            AppLog.plexNetwork.error("Decision request failed: \(error.localizedDescription)")
        }
    }

    /// Stop a Plex transcode session. Call this when stopping playback to free server resources
    /// and prevent timeouts when immediately starting a new session.
    func stopTranscodeSession(serverURL: String, authToken: String, sessionId: String) async {
        let endpoint = "/video/:/transcode/universal/stop"
        guard var components = URLComponents(string: "\(serverURL)\(endpoint)") else { return }
        components.queryItems = [URLQueryItem(name: "session", value: sessionId)]
        guard let url = components.url else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        do {
            _ = try await session.data(for: request)
        } catch {
            // Best-effort — don't block on failure
            AppLog.plexNetwork.error("Failed to stop transcode session \(sessionId): \(error.localizedDescription)")
        }
    }

    /// Get decision info from Plex about what playback method to use
    /// This also initializes the transcode session on the server
    func getPlaybackDecision(
        serverURL: String,
        authToken: String,
        ratingKey: String
    ) async throws -> PlaybackDecision {
        guard var components = URLComponents(string: "\(serverURL)/video/:/transcode/universal/decision") else {
            throw PlexAPIError.invalidURL
        }

        // Use parameters that request HLS with direct play/stream enabled
        components.queryItems = [
            URLQueryItem(name: "path", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "mediaIndex", value: "0"),
            URLQueryItem(name: "partIndex", value: "0"),
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "directPlay", value: "1"),
            URLQueryItem(name: "directStream", value: "1"),
            URLQueryItem(name: "directStreamAudio", value: "1"),
            URLQueryItem(name: "videoCodec", value: "h264,hevc"),
            URLQueryItem(name: "audioCodec", value: "aac,ac3,eac3,dca"),
            URLQueryItem(name: "subtitles", value: "auto"),
            URLQueryItem(name: "hasMDE", value: "1"),
            URLQueryItem(name: "X-Plex-Client-Profile-Name", value: "Generic"),
            URLQueryItem(name: "X-Plex-Token", value: authToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
            URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
            URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
            URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName)
        ]
        
        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }
        
        let container: PlaybackDecisionContainer = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )
        
        return container.MediaContainer
    }

    /// Build thumbnail URL
    func buildThumbnailURL(
        serverURL: String,
        authToken: String,
        thumbPath: String,
        width: Int = 400,
        height: Int = 600
    ) -> URL? {
        guard var components = URLComponents(string: "\(serverURL)/photo/:/transcode") else {
            return nil
        }

        components.queryItems = [
            URLQueryItem(name: "url", value: thumbPath),
            URLQueryItem(name: "width", value: "\(width)"),
            URLQueryItem(name: "height", value: "\(height)"),
            URLQueryItem(name: "minSize", value: "1"),
            URLQueryItem(name: "X-Plex-Token", value: authToken)
        ]

        return components.url
    }

    // MARK: - Search

    /// Search library
    func search(
        serverURL: String,
        authToken: String,
        query: String,
        sectionId: String? = nil,
        start: Int = 0,
        size: Int = 60
    ) async throws -> [PlexMetadata] {
        var urlString = "\(serverURL)/search"
        if let section = sectionId {
            urlString = "\(serverURL)/library/sections/\(section)/search"
        }

        guard var components = URLComponents(string: urlString) else {
            throw PlexAPIError.invalidURL
        }

        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "X-Plex-Container-Start", value: "\(start)"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(size)")
        ]

        guard let url = components.url else {
            throw PlexAPIError.invalidURL
        }

        let container: PlexMediaContainerWrapper = try await request(
            url,
            headers: plexHeaders(authToken: authToken)
        )

        return container.MediaContainer.Metadata ?? []
    }

    // MARK: - Live TV

    /// Check if the Plex server supports Live TV
    func getLiveTVCapabilities(
        serverURL: String,
        authToken: String
    ) async throws -> PlexLiveTVCapabilities {
        // Check for DVR/tuner capability by requesting the livetv endpoint
        guard let url = URL(string: "\(serverURL)/livetv/dvrs") else {
            throw PlexAPIError.invalidURL
        }

        do {
            let container: PlexDVRContainer = try await request(
                url,
                headers: plexHeaders(authToken: authToken)
            )

            let dvrs = container.MediaContainer.Dvr ?? []
            let hasDVRs = !dvrs.isEmpty

            // Log capabilities check result (GitHub #64 - DVB diagnostics)

            return PlexLiveTVCapabilities(
                allowTuners: hasDVRs,
                liveTVEnabled: hasDVRs,
                hasDVR: hasDVRs
            )
        } catch {
            // Log capability check failure (GitHub #64 - DVB diagnostics)

            // If the endpoint fails, Live TV is not available
            return PlexLiveTVCapabilities()
        }
    }

    /// Get all Live TV channels
    func getLiveTVChannels(
        serverURL: String,
        authToken: String
    ) async throws -> [PlexLiveTVChannel] {
        try await fetchDVRChannels(serverURL: serverURL, authToken: authToken)
    }

    /// Every DVR's channels, from its lineup. The grid carries the same fields
    /// inside each programme's Media array and is the fallback.
    private func fetchDVRChannels(
        serverURL: String,
        authToken: String
    ) async throws -> [PlexLiveTVChannel] {
        guard let dvrsURL = URL(string: "\(serverURL)/livetv/dvrs") else {
            throw PlexAPIError.invalidURL
        }

        let dvrContainer: PlexDVRContainer = try await request(
            dvrsURL,
            headers: plexHeaders(authToken: authToken)
        )

        // Every DVR, not just the first. A server with two tuners exposes two
        // DVRs with separate lineups, and taking `.first` silently dropped one
        // lineup's channels entirely — the guide simply never showed them.
        let dvrs = (dvrContainer.MediaContainer.Dvr ?? []).filter {
            $0.lineup != nil && $0.key != nil
        }
        guard !dvrs.isEmpty else {
            AppLog.plexNetwork.warning("No DVR or lineup found for Live TV")
            // Log missing DVR/lineup (GitHub #64 - DVB diagnostics)
            return []
        }

        // ALL Plex Live TV plays through the Plex server (tune → session).
        // No direct tuner (HDHomeRun) handoff: raw tuner URLs are LAN-only
        // and bypass the server's session/tuner management entirely.

        // Grid requires time parameters to return data
        let now = Int(Date().timeIntervalSince1970)
        let sixHoursLater = now + (6 * 3600)

        // The grid returns programs with channel info in each program's Media array
        nonisolated struct GridContainer: Codable {
            let MediaContainer: GridMediaContainer
        }
        nonisolated struct GridMediaContainer: Codable {
            let size: Int?
            let Metadata: [GridProgram]?
        }
        nonisolated struct GridProgram: Codable {
            let ratingKey: String?
            let key: String?
            let Media: [GridMedia]?
        }
        nonisolated struct GridMedia: Codable {
            let channelCallSign: String?
            let channelIdentifier: String?
            let channelThumb: String?
            let channelTitle: String?
            let channelVcn: String?  // Visual channel number
        }

        // The lineup lists a DVR's channels in a few KB. The grid buries them in
        // six hours of programmes, which a slow PMS takes 25s to produce (#338).
        nonisolated struct LineupContainer: Codable {
            let MediaContainer: LineupMediaContainer
        }
        nonisolated struct LineupMediaContainer: Codable {
            let Channel: [LineupChannel]?
        }
        nonisolated struct LineupChannel: Codable {
            let id: String?
            let title: String?
            let callSign: String?
            let vcn: String?
            let thumb: String?
        }

        // One request per DVR, fired together, so a cold load does not scale
        // with the number of tuners.
        struct DVRGridRequest {
            let dvrKey: String
            let providerPath: String
            let tunerName: String?
            let url: URL
            let lineupURL: URL
        }
        let requests: [DVRGridRequest] = dvrs.compactMap { dvr in
            guard let lineup = dvr.lineup, let dvrKey = dvr.key else { return nil }
            // Extract provider path using DVR key (e.g., tv.plex.providers.epg.xmltv:28)
            let providerPath = extractProviderPath(from: lineup, dvrKey: dvrKey)
            guard var components = URLComponents(string: "\(serverURL)/\(providerPath)/grid") else {
                AppLog.plexNetwork.warning("Could not build grid URL from lineup: \(lineup)")
                return nil
            }
            components.queryItems = [
                URLQueryItem(name: "type", value: "1,4"),
                URLQueryItem(name: "sort", value: "beginsAt"),
                URLQueryItem(name: "beginsAt<=", value: "\(sixHoursLater)"),
                URLQueryItem(name: "endsAt>=", value: "\(now)")
            ]
            guard let url = components.url,
                  let lineupURL = URL(string: "\(serverURL)/\(providerPath)/lineups/dvr/channels") else { return nil }
            // Named only when there is something to tell apart. One tuner means
            // its tab would list exactly what All Channels already does, so the
            // grouping stays off and the bar is just Favorites + All Channels.
            let tunerName = dvrs.count > 1 ? dvr.guideGroupName : nil
            return DVRGridRequest(dvrKey: dvrKey, providerPath: providerPath, tunerName: tunerName,
                                  url: url, lineupURL: lineupURL)
        }
        let headers = plexHeaders(authToken: authToken)
        let lineups: [LineupContainer?] = await fetchConcurrently(
            requests.map(\.lineupURL),
            headers: headers
        ).map { try? $0.get() }
        var listings: [[GridMedia]?] = lineups.map { lineup in
            guard let lineupChannels = lineup?.MediaContainer.Channel, !lineupChannels.isEmpty else { return nil }
            return lineupChannels.map { channel in
                GridMedia(
                    channelCallSign: channel.callSign,
                    channelIdentifier: channel.id,
                    channelThumb: channel.thumb,
                    // The grid's channelTitle is "<number> <name>". Same form
                    // here, so displayName strips the same thing from either.
                    channelTitle: channel.title.map { [channel.vcn, $0].compactMap { $0 }.joined(separator: " ") },
                    channelVcn: channel.vcn
                )
            }
        }

        // The grid, for any DVR whose lineup gave nothing.
        let missing = listings.indices.filter { listings[$0] == nil }
        if !missing.isEmpty {
            let grids: [GridContainer?] = await fetchConcurrently(
                missing.map { requests[$0].url },
                headers: headers,
                timeout: Self.guideTimeout
            ).map { try? $0.get() }
            for (index, grid) in zip(missing, grids) {
                listings[index] = grid.map { ($0.MediaContainer.Metadata ?? []).flatMap { $0.Media ?? [] } }
            }
        }

        // Unique channels across every DVR. Dedupe is by channel identifier and
        // FIRST WINS: a channel two tuners both carry is attributed to whichever DVR the server listed
        // first, rather than appearing twice under two groups. Results come
        // back in DVR order, so the concurrency does not change who wins.
        var seenChannels = Set<String>()
        var channels: [PlexLiveTVChannel] = []

        for (request, listing) in zip(requests, listings) {
            // One unreachable DVR must not cost the user every other tuner's
            // channels, so a failure is logged and skipped rather than thrown.
            // Only a total wipeout surfaces, as an empty list.
            guard let listing else {
                continue
            }

            for media in listing {
                guard let channelId = media.channelIdentifier,
                      !seenChannels.contains(channelId) else {
                    continue
                }

                seenChannels.insert(channelId)

                let channelTitle = media.channelTitle ?? "Channel \(channelId)"
                let channelNumber = media.channelVcn ?? channelId

                let channel = PlexLiveTVChannel(
                    ratingKey: channelId,
                    // Use the DVR's ACTUAL EPG provider (extracted from its
                    // lineup, e.g. tv.plex.providers.epg.cloud:157). The
                    // provider was previously hardcoded as epg.xmltv, which
                    // 400s the transcode start on DVRs using Plex's cloud EPG
                    // — the tune path pointed at a provider that doesn't exist
                    // on the server. The DVR key rides inside this path, which
                    // is how the tune finds the right DVR for the channel.
                    key: "/\(request.providerPath)/metadata/\(channelId)",
                    guid: nil,
                    type: "channel",
                    title: channelTitle,
                    summary: nil,
                    thumb: media.channelThumb,
                    art: nil,
                    year: nil,
                    channelCallSign: media.channelCallSign,
                    channelIdentifier: channelId,
                    channelShortTitle: nil,
                    channelThumb: media.channelThumb,
                    channelTitle: channelTitle,
                    channelNumber: channelNumber,
                    // No direct tuner handoff — all Plex Live TV plays through
                    // the server (tune → /livetv/sessions).
                    streamURL: nil,
                    // Groups the guide by tuner. Assigned here because this is
                    // the only point that knows which DVR served the lineup.
                    tunerName: request.tunerName
                )

                channels.append(channel)
            }
        }


        return channels
    }

    /// Fetches several pages at once and returns them in input order. Order is
    /// the point: callers dedupe first-wins across the pages, so the answer must
    /// not depend on which request landed first. Failures keep their error so a
    /// caller that gives up can throw the real one: a superseded load must still
    /// read as a cancellation, which the guide drops.
    private func fetchConcurrently<T: Decodable & Sendable>(
        _ urls: [URL],
        headers: [String: String],
        timeout: TimeInterval? = nil
    ) async -> [Result<T, Error>] {
        await withTaskGroup(of: (Int, Result<T, Error>).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    do {
                        let value: T = try await self.request(url, headers: headers, timeout: timeout)
                        return (index, .success(value))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var results = [Result<T, Error>](repeating: .failure(CancellationError()), count: urls.count)
            for await (index, result) in group {
                results[index] = result
            }
            return results
        }
    }

    /// Channel identifiers the user has favourited, in the order they arranged
    /// them in Plex's own guide.
    ///
    /// This lives on the ACCOUNT, not the server — `epg.provider.plex.tv`, a
    /// fourth provider host alongside the three in the Discover section. That is
    /// why nothing under `/livetv/dvrs/…` carries a favourite flag, and why one
    /// list can span a local tuner and Plex's free channels. Account token, like
    /// every other provider call.
    ///
    /// `FavoriteChannel[].id` is the same `channelIdentifier` the grid and the
    /// tune endpoint use, so no mapping is needed. Array order is the user's
    /// order and is the whole point: favourites are arranged by hand, and the
    /// merged channel list is sorted by number, which would destroy it.
    func getFavoriteChannelIdentifiers(authToken: String) async -> [String] {
        guard let url = URL(string: "https://epg.provider.plex.tv/settings/favoriteChannels") else {
            return []
        }

        var headers = plexHeaders(authToken: authToken)
        headers["Accept"] = "application/json"
        // Plex Web sends this on every provider call.
        headers["X-Plex-Provider-Version"] = "5.1"

        do {
            let data = try await requestData(url, headers: headers)
            let container = try JSONDecoder().decode(PlexFavoriteChannelContainer.self, from: data)
            let ids = (container.MediaContainer.FavoriteChannel ?? []).map(\.id)
            return ids
        } catch {
            // Best effort: an account with no favourites and a call that failed
            // both mean the same thing here — no Favourites tab.
            return []
        }
    }

    /// Tune a Plex Live TV channel and return its playback handshake values.
    ///
    /// Cloud-EPG / DVB DVRs require this tune step before the universal
    /// transcoder can open the stream: pointing `path` at the EPG channel
    /// metadata returns HTTP 400. Flow (verified against a live PMS):
    ///   POST /livetv/dvrs/{dvrKey}/channels/{channelId}/tune
    ///     ?X-Plex-Session-Identifier={sid}
    ///   → MediaSubscription → MediaGrabOperation → Metadata.key
    ///     = /livetv/sessions/{uuid}   (the session path)
    /// Some PMS variants (the cloud-EPG shape) carry NO
    /// Media.uuid anywhere in the tree, so the session key is the primary
    /// parse and Media.uuid only a legacy fallback.
    func tuneLiveTVChannel(
        serverURL: String,
        authToken: String,
        dvrKey: String,
        channelIdentifier: String
    ) async throws -> PlexLiveTVTuneResult {
        // Strip any scheme-style prefix (e.g. "id://") from the identifier.
        let channelId = channelIdentifier.contains("://")
            ? String(channelIdentifier.split(separator: "/").last ?? "")
            : channelIdentifier

        // One playback identity for the whole session: sent on tune, reused on
        // the transcoder decision/start and the timeline keepalive, so PMS
        // associates them as one client session instead of orphaning the grab.
        let sessionIdentifier = UUID().uuidString
        guard !channelId.isEmpty,
              var components = URLComponents(
                  string: "\(serverURL)/livetv/dvrs/\(dvrKey)/channels/\(channelId)/tune"
              ) else {
            throw PlexAPIError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "X-Plex-Session-Identifier", value: sessionIdentifier),
        ]
        guard let url = components.url else { throw PlexAPIError.invalidURL }

        var headers = plexHeaders(authToken: authToken)
        headers["Accept"] = "application/json"

        let data = try await requestData(url, method: "POST", headers: headers,
                                         timeout: Self.liveTuneTimeout)

        // The response shape varies between PMS versions and EPG providers:
        // XML <Video> can surface in JSON as "Video" OR "Metadata", and the
        // nesting under MediaGrabOperation isn't stable. Rather than pinning a
        // Codable shape, walk the tree.
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mediaContainer = root["MediaContainer"] as? [String: Any] else {
            throw PlexAPIError.parsingError
        }

        // Some PMS variants answer a FAILED tune with HTTP 200 and a container
        // carrying status -1 plus a message ("Could not tune...").
        if let status = mediaContainer["status"] as? Int, status != 0, status != 200 {
            let serverMessage = String((mediaContainer["message"] as? String ?? "").prefix(200))
            throw PlexLiveTuneError(serverMessage: serverMessage)
        }

        // PRIMARY: the live session's Metadata.key (/livetv/sessions/{uuid}).
        // Present in every observed variant, including the cloud-EPG shape
        // that carries no Media.uuid at all (cloud EPG). Part keys
        // (.../index.m3u8) are excluded — those are the raw playlist, not the
        // session path.
        func firstSessionKey(in node: Any) -> String? {
            if let dict = node as? [String: Any] {
                if let key = dict["key"] as? String,
                   key.hasPrefix("/livetv/sessions/"),
                   !key.lowercased().contains(".m3u8") {
                    return key
                }
                for value in dict.values {
                    if let key = firstSessionKey(in: value) { return key }
                }
            } else if let array = node as? [Any] {
                for value in array {
                    if let key = firstSessionKey(in: value) { return key }
                }
            }
            return nil
        }

        // LEGACY fallback: the Media entry's uuid (older PMS variants).
        func firstMediaUUID(in node: Any) -> String? {
            if let dict = node as? [String: Any] {
                if let mediaArray = dict["Media"] as? [[String: Any]] {
                    for media in mediaArray {
                        if let uuid = media["uuid"] as? String, !uuid.isEmpty { return uuid }
                    }
                } else if let media = dict["Media"] as? [String: Any],
                          let uuid = media["uuid"] as? String, !uuid.isEmpty {
                    return uuid
                }
                for value in dict.values {
                    if let uuid = firstMediaUUID(in: value) { return uuid }
                }
            } else if let array = node as? [Any] {
                for value in array {
                    if let uuid = firstMediaUUID(in: value) { return uuid }
                }
            }
            return nil
        }

        // The tune creates a live-session metadata item with a NUMERIC
        // ratingKey ("Added new metadata item (Live Session ...)"). The
        // /:/timeline keepalive needs it to resolve the playing item — EPG
        // programme keys are plex:// strings and 404 there.
        func firstNumericRatingKey(in node: Any) -> String? {
            if let dict = node as? [String: Any] {
                if let rk = dict["ratingKey"] {
                    if let n = rk as? Int { return String(n) }
                    if let s = rk as? String, !s.isEmpty, s.allSatisfy(\.isNumber) { return s }
                }
                for value in dict.values {
                    if let rk = firstNumericRatingKey(in: value) { return rk }
                }
            } else if let array = node as? [Any] {
                for value in array {
                    if let rk = firstNumericRatingKey(in: value) { return rk }
                }
            }
            return nil
        }

        /// Scan type of the VIDEO streams (Stream.streamType == 1) anywhere in
        /// the tune payload. PMS reports this on the dashboard, and the tune
        /// response already carries the stream tree — so the interlaced /
        /// progressive question is answerable at tune time, before the engine
        /// is asked to load.
        ///
        /// Walks rather than decodes, for the same reason the session key does:
        /// the nesting varies by PMS version and EPG provider. Dictionary order
        /// is not stable, so every candidate is collected and the answer does
        /// not depend on which one the walk met first: any interlaced stream
        /// makes the session interlaced, because a missed deinterlace is visible
        /// and a needless one is not.
        func videoScanTypes(in node: Any, into found: inout [String]) {
            if let dict = node as? [String: Any] {
                let isVideoStream = (dict["streamType"] as? Int) == 1
                    || (dict["streamType"] as? String) == "1"
                if isVideoStream, let scan = dict["scanType"] as? String, !scan.isEmpty {
                    found.append(scan.lowercased())
                }
                for value in dict.values {
                    videoScanTypes(in: value, into: &found)
                }
            } else if let array = node as? [Any] {
                for value in array {
                    videoScanTypes(in: value, into: &found)
                }
            }
        }

        // The Part key inside the grab is the DIRECT-PLAY stream: the DVR's
        // own HLS of the raw broadcast (/livetv/sessions/<uuid>/<tuner>/index.m3u8),
        // served without the universal transcoder.
        let sessionPath: String
        if let key = firstSessionKey(in: mediaContainer) {
            sessionPath = key
        } else if let uuid = firstMediaUUID(in: mediaContainer) {
            sessionPath = "/livetv/sessions/\(uuid)"
        } else {
            throw PlexAPIError.invalidResponse
        }

        var scanTypes: [String] = []
        videoScanTypes(in: mediaContainer, into: &scanTypes)
        let scanType: String? = scanTypes.isEmpty
            ? nil
            : (scanTypes.contains("progressive") && !scanTypes.contains { $0 != "progressive" }
                ? "progressive" : "interlaced")
        let sessionUUID = sessionPath.split(separator: "/").dropFirst(2).first.map(String.init)
            ?? sessionIdentifier
        return PlexLiveTVTuneResult(
            sessionUUID: sessionUUID,
            sessionPath: sessionPath,
            sessionIdentifier: sessionIdentifier,
            ratingKey: firstNumericRatingKey(in: mediaContainer),
            videoScanType: scanType
        )
    }

    /// Ask the universal transcoder to DECIDE how a tuned live session should
    /// play, using the client profile to negotiate. Server-authoritative: when
    /// the response grants direct play (mdeDecisionCode 1000) it carries the
    /// exact playable Part key — the session's own raw HLS playlist, served
    /// without the transcoder (all original streams intact, DVB teletext and
    /// mp2 included). Anything else falls back to the start.m3u8 leg.
    ///
    /// Verified against a live PMS: dp=1 → mde 1000 + Part
    /// key=/livetv/sessions/{uuid}/{consumer}/index.m3u8?offset=…; dp=0 →
    /// generalDecisionCode 1001 "Conversion OK" and start.m3u8 serves.
    func requestLiveTranscodeDecision(
        serverURL: String,
        authToken: String,
        sessionPath: String,
        sessionIdentifier: String,
        transcodeSessionId: String,
        directPlay: Bool
    ) async throws -> PlexLiveTVDecision {
        guard var components = URLComponents(string: "\(serverURL)/video/:/transcode/universal/decision") else {
            throw PlexAPIError.invalidURL
        }
        components.queryItems = PlexLiveTVChannel.universalLiveQueryItems(
            sessionPath: sessionPath,
            sessionIdentifier: sessionIdentifier,
            transcodeSessionId: transcodeSessionId,
            directPlay: directPlay,
            authToken: authToken
        )
        // Consensus wire form for the profile: '+' clause separators must be
        // %2B (a raw '+' in a query decodes as a space on strict parsers).
        guard let url = PlexLiveTVChannel.finalizedLiveURL(components) else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw PlexAPIError.invalidResponse
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mc = root["MediaContainer"] as? [String: Any] else {
            throw PlexAPIError.parsingError
        }

        var directPlayPartKey: String?
        func findDirectPlayPart(in node: Any) {
            guard directPlayPartKey == nil else { return }
            if let dict = node as? [String: Any] {
                if let decision = dict["decision"] as? String, decision == "directplay",
                   let key = dict["key"] as? String, key.hasPrefix("/livetv/sessions/") {
                    directPlayPartKey = key
                    return
                }
                for value in dict.values { findDirectPlayPart(in: value) }
            } else if let array = node as? [Any] {
                for value in array { findDirectPlayPart(in: value) }
            }
        }
        findDirectPlayPart(in: mc)

        return PlexLiveTVDecision(
            mdeDecisionCode: mc["mdeDecisionCode"] as? Int,
            generalDecisionCode: mc["generalDecisionCode"] as? Int,
            directPlayPartKey: directPlayPartKey
        )
    }

    /// Extract provider path from DVR key and lineup URL for EPG access
    /// The correct format is: tv.plex.providers.epg.xmltv:{dvrKey}
    private func extractProviderPath(from lineup: String, dvrKey: String) -> String {
        // Extract the provider identifier from the lineup URL
        // lineup://tv.plex.providers.epg.xmltv/... -> tv.plex.providers.epg.xmltv
        var providerIdentifier = lineup
        if providerIdentifier.hasPrefix("lineup://") {
            providerIdentifier = String(providerIdentifier.dropFirst("lineup://".count))
        }
        // Take just the first part before any / or #
        if let slashIndex = providerIdentifier.firstIndex(of: "/") {
            providerIdentifier = String(providerIdentifier[..<slashIndex])
        }
        if let hashIndex = providerIdentifier.firstIndex(of: "#") {
            providerIdentifier = String(providerIdentifier[..<hashIndex])
        }

        // Build the provider path using the DVR key
        // Format: tv.plex.providers.epg.xmltv:28
        return "\(providerIdentifier):\(dvrKey)"
    }

    /// Get Live TV guide (EPG) for specified channels and time range, across
    /// every DVR on the server. Taking only the first DVR left every channel of
    /// a second tuner with an empty row, since the channel list does cover all
    /// of them.
    func getLiveTVGuide(
        serverURL: String,
        authToken: String,
        channelIds: [String]? = nil,
        startTime: Date,
        endTime: Date
    ) async throws -> [PlexLiveTVGuideChannel] {
        // Get the DVR lineups to build the grid URLs
        guard let dvrsURL = URL(string: "\(serverURL)/livetv/dvrs") else {
            throw PlexAPIError.invalidURL
        }

        let dvrContainer: PlexDVRContainer = try await request(
            dvrsURL,
            headers: plexHeaders(authToken: authToken)
        )

        let startTimestamp = Int(startTime.timeIntervalSince1970)
        let endTimestamp = Int(endTime.timeIntervalSince1970)

        let gridURLs: [URL] = (dvrContainer.MediaContainer.Dvr ?? []).compactMap { dvr in
            guard let lineup = dvr.lineup, let dvrKey = dvr.key else { return nil }
            // Extract provider path using DVR key (e.g., tv.plex.providers.epg.xmltv:28)
            let providerPath = extractProviderPath(from: lineup, dvrKey: dvrKey)
            guard var components = URLComponents(string: "\(serverURL)/\(providerPath)/grid") else {
                return nil
            }
            var queryItems = [
                URLQueryItem(name: "type", value: "1,4"),  // 1=movies, 4=shows
                URLQueryItem(name: "sort", value: "beginsAt"),
                URLQueryItem(name: "beginsAt<=", value: "\(endTimestamp)"),
                URLQueryItem(name: "endsAt>=", value: "\(startTimestamp)")
            ]
            if let ids = channelIds, !ids.isEmpty {
                queryItems.append(URLQueryItem(name: "channelId", value: ids.joined(separator: ",")))
            }
            components.queryItems = queryItems
            return components.url
        }
        guard !gridURLs.isEmpty else {
            AppLog.plexNetwork.warning("No DVR or lineup found for Live TV guide")
            return []
        }

        // The grid returns flat programs with channel info in each program's Media array
        // We need to parse this and group by channel
        nonisolated struct GridEPGContainer: Codable {
            let MediaContainer: GridEPGMediaContainer
        }
        nonisolated struct GridEPGMediaContainer: Codable {
            let size: Int?
            let Metadata: [GridEPGProgram]?
        }
        nonisolated struct GridEPGProgram: Codable {
            let ratingKey: String?
            let key: String?
            let guid: String?
            let type: String?
            let title: String?
            let grandparentTitle: String?
            let parentTitle: String?
            let summary: String?
            let thumb: String?
            let art: String?
            let parentThumb: String?
            let parentArt: String?
            let grandparentThumb: String?
            let grandparentArt: String?
            let year: Int?
            let originallyAvailableAt: String?
            let index: Int?
            let parentIndex: Int?
            let contentRating: String?
            let Genre: [PlexGenreTag]?
            let Media: [GridEPGMedia]?
        }
        nonisolated struct GridEPGMedia: Codable {
            let channelCallSign: String?
            let channelIdentifier: String?
            let channelThumb: String?
            let channelTitle: String?
            let channelVcn: String?
            let beginsAt: Int?
            let endsAt: Int?
            /// Per airing, as "1" (PMS 1.43.4); the program itself never carries it (#429).
            let premiere: GridEPGFlexibleInt?
        }

        let results: [Result<GridEPGContainer, Error>] = await fetchConcurrently(
            gridURLs,
            headers: plexHeaders(authToken: authToken),
            timeout: Self.guideTimeout
        )
        let containers = results.compactMap { try? $0.get() }
        // Every DVR failing is a failure; some failing is a partial guide.
        if containers.isEmpty, case .failure(let error)? = results.first {
            throw error
        }

        let programs = containers.flatMap { $0.MediaContainer.Metadata ?? [] }

        // Group programs by channel and convert to PlexLiveTVGuideChannel format
        // Each program can have multiple Media entries representing different time slots
        var channelPrograms: [String: (channel: GridEPGMedia, programs: [PlexLiveTVProgram])] = [:]

        for program in programs {
            guard let mediaList = program.Media, !mediaList.isEmpty else {
                continue
            }

            // Iterate over ALL Media entries - each represents a time slot
            for media in mediaList {
                guard let channelId = media.channelIdentifier else {
                    continue
                }

                // Convert to PlexLiveTVProgram for this time slot
                let liveTVProgram = PlexLiveTVProgram(
                    ratingKey: program.ratingKey,
                    key: program.key,
                    guid: program.guid,
                    type: program.type,
                    title: program.title ?? "Unknown",
                    grandparentTitle: program.grandparentTitle,
                    parentTitle: program.parentTitle,
                    summary: program.summary,
                    thumb: program.thumb,
                    art: program.art,
                    parentThumb: program.parentThumb,
                    parentArt: program.parentArt,
                    grandparentThumb: program.grandparentThumb,
                    grandparentArt: program.grandparentArt,
                    year: program.year,
                    originallyAvailableAt: program.originallyAvailableAt,
                    beginsAt: media.beginsAt,
                    endsAt: media.endsAt,
                    onAir: nil,
                    live: nil,
                    premiere: media.premiere?.value == 1,
                    Genre: program.Genre,
                    Media: nil,
                    index: program.index,
                    parentIndex: program.parentIndex,
                    contentRating: program.contentRating
                )

                if channelPrograms[channelId] == nil {
                    channelPrograms[channelId] = (channel: media, programs: [])
                }
                channelPrograms[channelId]?.programs.append(liveTVProgram)
            }
        }

        // Convert to PlexLiveTVGuideChannel array
        let guideChannels = channelPrograms.map { (channelId, data) -> PlexLiveTVGuideChannel in
            PlexLiveTVGuideChannel(
                ratingKey: channelId,
                key: nil,
                guid: nil,
                channelIdentifier: channelId,
                channelTitle: data.channel.channelTitle,
                channelNumber: data.channel.channelVcn,
                channelThumb: data.channel.channelThumb,
                Metadata: data.programs
            )
        }

        return guideChannels
    }

    /// Build Live TV stream URL for a channel
    func buildLiveTVStreamURL(
        serverURL: String,
        authToken: String,
        channelKey: String
    ) -> URL? {
        guard var components = URLComponents(string: "\(serverURL)\(channelKey)") else {
            return nil
        }

        components.queryItems = [
            URLQueryItem(name: "X-Plex-Token", value: authToken),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: PlexAPI.clientIdentifier),
            URLQueryItem(name: "X-Plex-Platform", value: PlexAPI.platform),
            URLQueryItem(name: "X-Plex-Device", value: PlexAPI.deviceName),
            URLQueryItem(name: "X-Plex-Product", value: PlexAPI.productName)
        ]

        return components.url
    }

    // MARK: - Helper Methods

    /// Generate standard Plex API headers
    /// - Parameters:
    ///   - authToken: The authentication token
    ///   - userId: Optional user ID for Plex Home profile switching (X-Plex-User-Id header)
    func plexHeaders(authToken: String, userId: Int? = nil) -> [String: String] {
        var headers = [
            "X-Plex-Token": authToken,
            "X-Plex-Client-Identifier": PlexAPI.clientIdentifier,
            "X-Plex-Product": PlexAPI.productName,
            "X-Plex-Platform": PlexAPI.platform,
            "X-Plex-Device": PlexAPI.deviceName,
            "X-Plex-Device-Name": PlexAPI.deviceName
        ]

        // Add user context header for Plex Home profile switching
        if let userId = userId {
            headers["X-Plex-User-Id"] = String(userId)
        }

        return headers
    }

    // MARK: - Plex Home Users

    /// Get all users in the Plex Home (managed profiles)
    /// GET https://plex.tv/api/home/users (XML) or /api/v2/home/users (JSON)
    func getHomeUsers(authToken: String) async throws -> [PlexHomeUser] {
        // Try the v2 JSON endpoint first
        let v2URL = URL(string: "\(PlexAPI.baseUrl)/api/v2/home/users")!

        var headers = plexHeaders(authToken: authToken)
        headers["Accept"] = "application/json"

        do {
            let data = try await requestData(v2URL, headers: headers)

            let decoder = JSONDecoder()

            // Try wrapped format: {"users": [...]} or {"home": {"users": [...]}}
            if let response = try? decoder.decode(PlexHomeUsersResponse.self, from: data) {
                return response.users
            }

            // Try home wrapper: {"home": {..., "users": [...]}}
            if let homeWrapper = try? decoder.decode(PlexHomeWrapper.self, from: data) {
                return homeWrapper.users
            }

            // Try direct array format: [...]
            if let users = try? decoder.decode([PlexHomeUser].self, from: data) {
                return users
            }

            AppLog.plexNetwork.error("Could not decode home users JSON response")
        } catch {
            AppLog.plexNetwork.error("v2 endpoint failed: \(SensitiveDataRedactor.redact("\(error)"))")
        }

        // Fallback: try the XML endpoint and parse it
        AppLog.plexNetwork.info("Trying XML endpoint...")
        let xmlURL = URL(string: "\(PlexAPI.baseUrl)/api/home/users")!

        let xmlData = try await requestData(xmlURL, headers: plexHeaders(authToken: authToken))

        if let xmlString = String(data: xmlData, encoding: .utf8) {
            let users = parseHomeUsersXML(xmlString)
            return users
        }

        throw PlexAPIError.parsingError
    }

    /// Parse home users from XML response
    /// Format: <home ...><users><user id="..." title="..." .../></users></home>
    private func parseHomeUsersXML(_ xml: String) -> [PlexHomeUser] {
        var users: [PlexHomeUser] = []

        // Simple regex-based XML parsing for <user .../> elements
        let userPattern = "<user\\s+([^>]+)/>"
        guard let regex = try? NSRegularExpression(pattern: userPattern, options: []) else {
            AppLog.plexNetwork.error("Failed to create user regex")
            return users
        }

        let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))

        for match in matches {
            guard let attrRange = Range(match.range(at: 1), in: xml) else { continue }
            let attributes = String(xml[attrRange])

            // Extract a single attribute value by name
            func attr(_ name: String) -> String? {
                let pattern = "\(name)=\"([^\"]*)\""
                guard let attrRegex = try? NSRegularExpression(pattern: pattern),
                      let attrMatch = attrRegex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)),
                      let valueRange = Range(attrMatch.range(at: 1), in: attributes) else {
                    return nil
                }
                return String(attributes[valueRange])
            }

            guard let idStr = attr("id"), let id = Int(idStr),
                  let uuid = attr("uuid"),
                  let title = attr("title") else {
                continue
            }

            let user = PlexHomeUser(
                id: id,
                uuid: uuid,
                title: title,
                username: attr("username"),
                friendlyName: attr("friendlyName"),
                thumb: attr("thumb"),
                email: attr("email"),
                admin: attr("admin") == "1",
                restricted: attr("restricted") == "1",
                protected: attr("protected") == "1",
                guest: attr("guest") == "1",
                restrictionProfile: attr("restrictionProfile")
            )
            users.append(user)
        }

        return users
    }

    /// Get the access token for a specific server URL using the user's auth token
    /// This is used after switching users to get a server-specific access token
    func getServerAccessToken(authToken: String, serverURL: String, serverName: String? = nil) async -> String? {
        do {
            let servers = try await getServers(authToken: authToken)

            // Extract the machine identifier from plex.direct URL if present
            // Format: https://IP.MACHINEID.plex.direct:PORT
            var targetMachineId: String?
            if serverURL.contains(".plex.direct") {
                let components = serverURL.components(separatedBy: ".")
                if components.count >= 3 {
                    // The machine ID is the second-to-last component before "plex.direct"
                    targetMachineId = components[1]
                }
            }

            // Find a server that matches
            for server in servers {

                // Check if machine identifier matches
                if let targetMachineId = targetMachineId,
                   let serverMachineId = server.machineIdentifier,
                   serverMachineId == targetMachineId {
                    if let accessToken = server.accessToken {
                        return accessToken
                    }
                }

                // Also check by clientIdentifier (sometimes used interchangeably)
                if let targetMachineId = targetMachineId,
                   server.clientIdentifier == targetMachineId {
                    if let accessToken = server.accessToken {
                        return accessToken
                    }
                }

                // Check connections - look for matching plex.direct URL or same host
                for connection in server.connections ?? [] {
                    // Direct match
                    if serverURL == connection.uri {
                        if let accessToken = server.accessToken {
                            return accessToken
                        }
                    }

                    // Check if connection URI contains the same plex.direct identifier
                    if let targetMachineId = targetMachineId,
                       connection.uri.contains(targetMachineId) {
                        if let accessToken = server.accessToken {
                            return accessToken
                        }
                    }

                    // Partial match for same server
                    if serverURL.contains(connection.uri) || connection.uri.contains(serverURL) {
                        if let accessToken = server.accessToken {
                            return accessToken
                        }
                    }
                }

                // If we found a server with accessToken (last resort - only 1 server in list)
                if servers.count == 1, let accessToken = server.accessToken {
                    return accessToken
                }
            }

            // A raw-address fallback URL matches no advertised uri: match address and port,
            // only when one server has them (two LANs can share a private address)
            // and it carries the selected server's name.
            if let url = URL(string: serverURL), let host = url.host {
                let matches = servers.filter { server in
                    (server.connections ?? []).contains { $0.address == host && $0.port == url.port }
                }
                if matches.count == 1, matches[0].name == serverName, let accessToken = matches[0].accessToken {
                    return accessToken
                }
            }

            // No per-server token found. Returning the input plex.tv-level
            // authToken here was the previous behavior, but for accounts
            // that have multiple servers in their resources list (server
            // owner of one + friend-share on another, or two friend-shares),
            // the matching above can fall through. The plex.tv-level token
            // doesn't authenticate against the target PMS the same way a
            // per-server access token does — the server logs the request
            // as "Signed-in Token ()" with no user attribution and treats
            // the user as guest, returning 401 on per-section/streaming
            // endpoints. Returning nil instead lets the caller (selectUser)
            // keep the per-server token that selectServer set up at sign-in.
            AppLog.plexNetwork.warning("No per-server token found for serverURL=\(SensitiveDataRedactor.redact(serverURL)); returning nil to preserve existing selectedServerToken")
            return nil
        } catch {
            AppLog.plexNetwork.error("Failed to get server access token: \(SensitiveDataRedactor.redact("\(error)")), returning nil")
            return nil
        }
    }

    /// Switch to a home user profile (validates PIN if protected)
    /// POST https://plex.tv/api/v2/home/users/{uuid}/switch
    /// - Returns: The user's auth token if switch succeeded, nil if PIN invalid
    func switchToHomeUser(userUUID: String, pin: String?, authToken: String) async throws -> String? {
        guard let url = URL(string: "\(PlexAPI.baseUrl)/api/v2/home/users/\(userUUID)/switch") else {
            throw PlexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Accept")

        // Add standard Plex headers
        for (key, value) in plexHeaders(authToken: authToken) {
            request.addValue(value, forHTTPHeaderField: key)
        }

        // Add PIN if provided
        if let pin = pin, !pin.isEmpty {
            request.addValue(pin, forHTTPHeaderField: "X-Plex-Pin")
        }

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse
        }

        return try Self.homeUserToken(status: httpResponse.statusCode, data: data)
    }

    /// Reads a /switch response: the profile's token, nil when the PIN was refused
    /// (401) or missing (403). A success without a token throws: the caller's own
    /// token must never stand in for the profile's.
    nonisolated static func homeUserToken(status: Int, data: Data) throws -> String? {
        switch status {
        case 200, 201:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let userToken = json["authToken"] as? String else {
                throw PlexAPIError.parsingError
            }
            return userToken
        case 401, 403:
            return nil
        default:
            throw PlexAPIError.httpError(statusCode: status, data: data)
        }
    }
}

// MARK: - URLSessionDelegate (SSL Certificate Handling)

extension PlexNetworkManager: URLSessionTaskDelegate {
    /// Handle SSL certificate challenges for self-signed certificates
    nonisolated func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if PlexCertificateDelegate.trustsUnverifiedCertificate(for: challenge.protectionSpace) {
            let credential = URLCredential(trust: serverTrust)
            completionHandler(.useCredential, credential)
        } else {
            // Use default handling for other hosts (like plex.tv)
            completionHandler(.performDefaultHandling, nil)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(PlexCertificateDelegate.redirected(request, from: response.url))
    }
}

// MARK: - Live TV Tune Result

/// Account-level favourite channels (`epg.provider.plex.tv/settings/favoriteChannels`).
nonisolated struct PlexFavoriteChannelContainer: Codable, Sendable {
    let MediaContainer: PlexFavoriteChannelMediaContainer
}

nonisolated struct PlexFavoriteChannelMediaContainer: Codable, Sendable {
    let size: Int?
    let FavoriteChannel: [PlexFavoriteChannel]?
}

nonisolated struct PlexFavoriteChannel: Codable, Sendable {
    /// Matches `channelIdentifier` on the grid and the tune endpoint.
    let id: String
    /// `server://{machineIdentifier}/{providerPath}` — which server and DVR the
    /// favourite belongs to. Unused for now: ids already carry the provider's
    /// own channel id, so a cross-server collision would be the same channel.
    let source: String?
    let title: String?
    let vcn: String?
}

/// Result of tuning a Plex Live TV channel.
nonisolated struct PlexLiveTVTuneResult: Sendable {
    /// The livetv session uuid (derived from the session path).
    let sessionUUID: String
    /// Exact session key from the tune response (/livetv/sessions/{uuid}) —
    /// the `path` PMS expects on universal transcoder decision/start requests.
    let sessionPath: String
    /// Playback identity generated for the tune request, reused on decision,
    /// start, and the timeline keepalive so PMS links them as one consumer.
    let sessionIdentifier: String
    /// Numeric ratingKey of the live-session metadata item the tune created.
    /// The /:/timeline keepalive needs it to resolve the playing item.
    let ratingKey: String?

    /// Scan type PMS reported for the video stream ("interlaced" / "progressive"),
    /// or nil when this PMS/provider does not report one. Decides whether the
    /// channel needs the deinterlacing path; nil must be treated as "assume
    /// interlaced", since combing is far worse than a decode we didn't need.
    let videoScanType: String?
}

/// Universal-transcoder verdict for a tuned live session.
nonisolated struct PlexLiveTVDecision: Sendable {
    /// 1000 = "Direct play OK."
    let mdeDecisionCode: Int?
    /// 1001 = "Direct play not available; Conversion OK."
    let generalDecisionCode: Int?
    /// When direct play was granted: the session's raw HLS playlist key
    /// (/livetv/sessions/{uuid}/{consumer}/index.m3u8?offset=…).
    let directPlayPartKey: String?
}

// MARK: - API Errors

enum PlexAPIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpError(statusCode: Int, data: Data?)
    case parsingError
    case authenticationFailed
    case notFound
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL"
        case .invalidResponse:
            return "Invalid server response"
        case .httpError(let statusCode, _):
            return "HTTP error: \(statusCode)"
        case .parsingError:
            return "Failed to parse response"
        case .authenticationFailed:
            return "Authentication failed"
        case .notFound:
            return "Item not found"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        }
    }
}

/// PMS refused a Live TV tune (status -1, "Could not tune channel..."). PMS
/// answers the same for every tuner fault, but in practice it is usually every
/// tuner being in use.
///
/// Its own type rather than a `PlexAPIError` case: a new case with a payload
/// renumbers the NSError code of every payload-free case.
nonisolated struct PlexLiveTuneError: LocalizedError {
    let serverMessage: String

    var errorDescription: String? { "Tune failed: \(serverMessage)" }
}

// MARK: - Playback Decision Models

nonisolated struct PlaybackDecisionContainer: Codable, Sendable {
    let MediaContainer: PlaybackDecision
}

nonisolated struct PlaybackDecision: Codable, Sendable {
    let size: Int?
    let directPlayDecisionCode: Int?
    let directPlayDecisionText: String?
    let generalDecisionCode: Int?
    let generalDecisionText: String?
    let transcodeDecisionCode: Int?
    let transcodeDecisionText: String?
    // MDE (Media Decision Engine) fields - used when hasMDE=1
    let mdeDecisionCode: Int?
    let mdeDecisionText: String?

    /// Check if direct play is available
    var canDirectPlay: Bool {
        // Code 1000 = "Direct play OK" (from either directPlay or MDE)
        directPlayDecisionCode == 1000 || mdeDecisionCode == 1000
    }

    /// Check if transcoding is required/available
    var requiresTranscode: Bool {
        !canDirectPlay && transcodeDecisionCode != nil
    }
}
