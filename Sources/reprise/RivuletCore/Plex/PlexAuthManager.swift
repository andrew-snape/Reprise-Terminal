// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  PlexAuthManager.swift
//  Rivulet
//
//  Adapted from plex_watchOS AuthManager
//  Handles Plex PIN-based authentication flow
//

import Foundation
import OSLog
import SwiftUI
import Combine

// MARK: - Auth State

enum PlexAuthState: Equatable {
    case idle
    case requestingPin
    case waitingForPIN(code: String, pinId: Int)
    case authenticated
    case selectingServer(servers: [PlexDevice])
    case error(message: String)

    static func == (lhs: PlexAuthState, rhs: PlexAuthState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle): return true
        case (.requestingPin, .requestingPin): return true
        case (.waitingForPIN(let c1, let p1), .waitingForPIN(let c2, let p2)):
            return c1 == c2 && p1 == p2
        case (.authenticated, .authenticated): return true
        case (.selectingServer(let s1), .selectingServer(let s2)):
            return s1.map(\.clientIdentifier) == s2.map(\.clientIdentifier)
        case (.error(let m1), .error(let m2)): return m1 == m2
        default: return false
        }
    }
}

// MARK: - Auth Manager

@MainActor
class PlexAuthManager: ObservableObject {
    static let shared = PlexAuthManager()

    /// Handoffs to whatever holds cached library / hub / metadata content.
    ///
    /// This manager owns identity, not content, and the content store is per
    /// platform: tvOS has `PlexDataStore`, iOS has `IOSPlexSession`. Calling
    /// `PlexDataStore.shared` directly from here is what kept the whole auth
    /// stack pinned to the tvOS target. The host sets these at launch.
    ///
    /// `onAuthenticated` is awaited on purpose. It prefetches libraries as part
    /// of sign-in so the sidebar renders with library tabs on its first build;
    /// fire-and-forget would reintroduce the empty-latch it was added to fix.
    static var onAuthenticated: (@MainActor () async -> Void)?
    static var onSignedOut: (@MainActor () -> Void)?

    // MARK: - Published State

    @Published var state: PlexAuthState = .idle
    @Published var authToken: String?
    @Published var username: String?
    /// The signed-in account's avatar, from the same /api/v2/user payload as
    /// `username`. Persisted so it survives relaunch without a refetch.
    @Published var userThumbURL: URL?
    @Published var selectedServer: PlexDevice?
    @Published var selectedServerURL: String?

    /// The token every content request uses. It is the account's server token
    /// only while the account itself is the profile in use; a Plex Home profile
    /// gets its own, and nil withholds content until that profile is entered.
    @Published private(set) var selectedServerToken: String?

    /// Whether we can currently reach the Plex server (separate from authentication)
    @Published var isConnected: Bool = true

    /// Error message when connection fails (displayed to user)
    @Published var connectionError: String?

    // MARK: - Private Properties

    private let networkManager = PlexNetworkManager.shared
    private var pollingTask: Task<Void, Never>?
    private var serverSelectionTask: Task<Bool, Never>?
    private let userDefaults = UserDefaults.standard

    /// Rank a local plex.direct (TLS) connection above local plain HTTP, and move a
    /// saved plain-HTTP address onto one at launch. The app sets this before first
    /// use: a laptop joins other people's networks, where a LAN address may be anyone.
    /// A server with no working TLS address still connects over HTTP.
    static var prefersSecureLocalConnections = false

    // UserDefaults keys (non-sensitive data only)
    private let usernameKey = "plexUsername"
    private let accountUserIDKey = "plexAccountUserID"
    private let userThumbKey = "plexUserThumb"
    private let serverURLKey = "selectedServerURL"
    private let serverNameKey = "selectedServerName"
    /// The selected server's machineIdentifier; a probe of the saved URL must answer with it.
    private let serverMachineIDKey = "selectedServerMachineID"
    /// Sentinel set after a successful auth. Used to detect fresh installs —
    /// UserDefaults is wiped on app uninstall but Keychain persists, so if this
    /// flag is missing while the Keychain still has tokens, the Keychain data
    /// is stale from a previous install and must be cleared.
    private let hasPersistedSessionKey = "plexHasPersistedSession"

    // Legacy UserDefaults keys (for migration only)
    private let legacyTokenKey = "plexAuthToken"
    private let legacyServerTokenKey = "selectedServerToken"

    // Keychain keys (secure storage for tokens)
    private let keychainTokenKey = "plexAuthToken"
    private let keychainServerTokenKey = "selectedServerToken"

    // MARK: - Initialization

    private init() {
        // Migrate tokens from UserDefaults to Keychain (one-time migration)
        migrateTokensToKeychain()

        // Detect stale Keychain data from a previous install.
        // On tvOS/iOS, Keychain items with kSecAttrAccessibleAfterFirstUnlock
        // persist across app uninstalls, but UserDefaults is wiped. If we see
        // a Keychain token but no record of a prior session in UserDefaults,
        // this is a fresh install — clear the stale Keychain data so the auth
        // flow starts from a clean state.
        let hasPersistedSession = userDefaults.bool(forKey: hasPersistedSessionKey)
        let keychainHasToken = KeychainHelper.get(keychainTokenKey) != nil
            || KeychainHelper.get(keychainServerTokenKey) != nil
            || KeychainHelper.get(PlexProfileSession.keychainKey) != nil
        if !hasPersistedSession && keychainHasToken {
            AppLog.plexAuth.warning("Detected stale Keychain data from previous install, clearing")
            KeychainHelper.delete(keychainTokenKey)
            KeychainHelper.delete(keychainServerTokenKey)
            PlexProfileSession.delete()
            state = .idle
            return
        }

        // Load tokens from Keychain (secure)
        authToken = KeychainHelper.get(keychainTokenKey)

        // Load non-sensitive data from UserDefaults
        username = userDefaults.string(forKey: usernameKey)
        userThumbURL = userDefaults.string(forKey: userThumbKey).flatMap { URL(string: $0) }
        selectedServerURL = userDefaults.string(forKey: serverURLKey)

        // A saved Home profile starts on its own stored token or on none.
        switch storedContent {
        case .account: selectedServerToken = accountServerToken
        case .profile(let token): selectedServerToken = token
        case .withheld, .unresolved: selectedServerToken = nil
        }

        if authToken != nil {
            state = .authenticated

            // A saved loopback address can never reach the server: clear it for re-selection.
            if let url = selectedServerURL,
               let host = URL(string: url)?.host,
               Self.isLoopbackAddress(host) {
                AppLog.plexAuth.warning("Saved URL is a loopback address, will re-select on next server fetch")
                // Clear the bad URL - will trigger re-selection
                selectedServerURL = nil
                userDefaults.removeObject(forKey: serverURLKey)
            }

            if let url = selectedServerURL {
                Task { await upgradeConnectionIfBetterExists(from: url) }
            }
        }
    }

    /// Launch reuses a saved URL for as long as it answers, so a URL won in a
    /// bad moment sticks: raw HTTPS browses but cannot play (#314), and relay
    /// caps playback at 480p. The app starts on the saved URL; this re-probes
    /// in the background and switches only to a direct URL playback can use,
    /// never sideways (relay to raw HTTPS would trade 480p for no playback).
    /// A saved remote URL is re-probed too: it works from the LAN through the
    /// router (Plex shows the public IP), and nothing else would move it back
    /// onto the local connection.
    private func upgradeConnectionIfBetterExists(from url: String) async {
        guard let token = authToken,
              let servers = try? await networkManager.getServers(authToken: token) else { return }
        let server = servers.first(where: { urlBelongs(url, to: $0) })
            ?? savedServerName.flatMap { name in servers.first(where: { $0.name == name }) }
        guard let server else { return }
        let savedIsLocal = server.connections?.contains {
            $0.local && (URL(string: $0.uri)?.host == URL(string: url)?.host || url.hasPrefix($0.uri))
        } == true
        let wantsTLS = Self.prefersSecureLocalConnections && url.hasPrefix("http://")
        if !wantsTLS, Self.isPlayableDirectURL(url),
           savedIsLocal || server.connections?.contains(where: { $0.local }) != true { return }
        guard let best = await findBestConnection(for: server, reuseLastGood: false),
              Self.isPlayableDirectURL(best),
              best != url,
              selectedServerURL == url else { return }
        AppLog.plexAuth.info("Upgrading connection \(SensitiveDataRedactor.redact(url)) -> \(SensitiveDataRedactor.redact(best))")
        selectedServerURL = best
        userDefaults.set(best, forKey: serverURLKey)
        userDefaults.set(server.machineIdentifier, forKey: serverMachineIDKey)
    }

    /// Migrate tokens from UserDefaults to Keychain (one-time, for existing users)
    private func migrateTokensToKeychain() {
        // Check if auth token exists in UserDefaults but not in Keychain
        if let legacyToken = userDefaults.string(forKey: legacyTokenKey),
           KeychainHelper.get(keychainTokenKey) == nil {
            KeychainHelper.set(legacyToken, forKey: keychainTokenKey)
            userDefaults.removeObject(forKey: legacyTokenKey)
        }

        // Check if server token exists in UserDefaults but not in Keychain
        if let legacyServerToken = userDefaults.string(forKey: legacyServerTokenKey),
           KeychainHelper.get(keychainServerTokenKey) == nil {
            KeychainHelper.set(legacyServerToken, forKey: keychainServerTokenKey)
            userDefaults.removeObject(forKey: legacyServerTokenKey)
        }
    }

    // MARK: - Public Methods

    /// Start the PIN authentication flow
    func startPINAuthentication() async {
        state = .requestingPin

        do {
            let (pinCode, pinId) = try await networkManager.requestPin()
            state = .waitingForPIN(code: pinCode, pinId: pinId)
            startPollingForAuth(pinId: pinId)
        } catch {
            state = .error(message: "Failed to get PIN: \(error.localizedDescription)")
            scheduleErrorDismissal()
        }
    }

    /// Cancel ongoing authentication
    func cancelAuthentication() {
        pollingTask?.cancel()
        pollingTask = nil
        state = .idle
    }

    /// Select a server from the list
    /// Returns true if connection was successful, false otherwise
    @discardableResult
    func selectServer(_ server: PlexDevice) async -> Bool {
        // Cancel any in-progress server selection
        serverSelectionTask?.cancel()

        // Create a tracked task for the connection test
        let task = Task { @MainActor () -> Bool in
            if let workingURL = await findBestConnection(for: server) {
                // A profile's stored token was issued for the server it was entered on.
                let serverChanged = selectedServerURL.map { !urlBelongs($0, to: server) } ?? false

                // Flip identity + URL + token atomically once the connection
                // is verified. Setting `selectedServer = server` eagerly
                // (before the async test) caused a confusing UI / data-
                // fetch mismatch on multi-server accounts: views bound to
                // `selectedServer.name` showed the newly-picked server's
                // name while in-flight fetches still used the previous
                // `selectedServerURL`. On a failed connection test the
                // same path left users staring at a "you are on server X"
                // label while data continued to come from whichever server
                // they'd been on before. User-visible symptom: the UI
                // labels you as on one Plex server while the libraries
                // and items you see come from a different one.
                selectedServer = server
                selectedServerURL = workingURL
                userDefaults.set(selectedServerURL, forKey: serverURLKey)
                userDefaults.set(server.name, forKey: serverNameKey)
                userDefaults.set(server.machineIdentifier, forKey: serverMachineIDKey)

                // For shared servers, use server-specific accessToken; for owned, use user's authToken
                await adoptAccountServerToken(server.accessToken ?? authToken, serverChanged: serverChanged)

                isConnected = true
                connectionError = nil
                state = .authenticated

                // Prefetch libraries as part of sign-in so the sidebar renders with
                // library tabs on first build. Without this, the sidebar's
                // conditional TabSection can latch to "empty" and not recover when
                // libraries load asynchronously later.
                await Self.onAuthenticated?()

                return true
            } else {
                isConnected = false
                connectionError = "Could not connect to server. Check your network."
                state = .error(message: "Could not connect to server. Check your network.")
                // Don't auto-dismiss - let user see the error and retry
                return false
            }
        }

        serverSelectionTask = task
        return await task.value
    }

    /// Find the best working connection for a server.
    ///
    /// Launch-latency design (2026-06-10): the old implementation probed
    /// candidates SERIALLY with a 5s timeout each — a few dead candidates
    /// (stale local IP, unresolvable plex.direct, blocked HTTPS) meant 15-30s
    /// of black screen before any content could fetch. Now:
    ///  1. FAST PATH: the persisted last-known-good URL is tested first and
    ///     used immediately when it still works (typical warm launch: <1s).
    ///  2. Otherwise all candidate CHAINS probe in PARALLEL and the winner is
    ///     the first success in PRIORITY order (a slow-but-better chain still
    ///     beats a fast-but-worse one; relay only wins when everything above
    ///     it has completed and failed). Worst case ≈ the slowest single
    ///     chain instead of the sum of all of them.
    ///
    /// Chain priority (unchanged semantics from the serial ladder):
    /// - If httpsRequired=true + local: plex.direct (valid TLS cert) > HTTP > HTTPS
    /// - If httpsRequired=false + local: HTTP (fastest) > plex.direct
    /// - Remote: plex.direct URLs from the API
    /// - Relay: strictly last resort
    private func findBestConnection(for server: PlexDevice, reuseLastGood: Bool = true) async -> String? {
        // Probes carry no token; a candidate counts only when it answers as this server.
        let expectedID = server.machineIdentifier

        // FAST PATH — last-known-good URL, but only when it plausibly belongs
        // to THIS server (matching a connection's host:port or embedding the
        // machineIdentifier, as plex.direct URLs do). Guards the switch-server
        // flow against reusing another server's URL.
        if reuseLastGood, let lastGood = selectedServerURL, urlBelongs(lastGood, to: server) {
            AppLog.plexAuth.info("Trying last-known-good URL first: \(SensitiveDataRedactor.redact(lastGood))")
            if await testConnection(lastGood, expecting: expectedID) != nil {
                AppLog.plexAuth.info("Last-known-good works, skipping the probe ladder")
                return lastGood
            }
            AppLog.plexAuth.error("Last-known-good failed; racing all candidates")
        }

        let validConnections = (server.connections ?? [])
            .filter { !Self.isLoopbackAddress($0.address) }

        // Sort by preference: local non-relay > remote > relay
        let sortedConnections = validConnections.sorted { conn1, conn2 in
            connectionScore(conn1) > connectionScore(conn2)
        }

        // Build the prioritized probe chains. Index order IS the priority order,
        // and it goes by what playback can use: every direct URL the players
        // accept (any connection, score order) outranks every raw-HTTPS URL,
        // which only the API can use (#314), and relay stays last. A remote
        // plex.direct URL therefore beats a local raw IP over HTTPS.
        var chains: [@Sendable () async -> String?] = []

        let directConnections = sortedConnections.filter { !$0.relay }
        for connection in directConnections {
            chains.append { [weak self] in
                await self?.probePlayable(connection, expecting: expectedID)
            }
        }
        for connection in directConnections {
            chains.append { [weak self] in
                await self?.probeRawHTTPS(connection, expecting: expectedID)
            }
        }

        // Strictly last: relay. As the lowest-priority chain it can only win
        // once every chain above it has completed and failed.
        if let relayConnection = server.connections?.first(where: { $0.relay }) {
            chains.append { [weak self] in
                guard let self else { return nil }
                AppLog.plexAuth.info("Trying relay as fallback: \(SensitiveDataRedactor.redact(relayConnection.uri))")
                if await self.testConnection(relayConnection.uri, expecting: expectedID) != nil {
                    return relayConnection.uri
                }
                return nil
            }
        }

        guard !chains.isEmpty else { return nil }
        if let winner = await raceByPriority(chains) {
            return winner
        }

        return nil
    }

    /// Run all probe chains concurrently and return the first success in
    /// PRIORITY (index) order: a success at index i wins only once every
    /// chain at a lower index has completed without success. Remaining
    /// chains are cancelled once a winner is chosen.
    private func raceByPriority(_ chains: [@Sendable () async -> String?]) async -> String? {
        await withTaskGroup(of: (Int, String?).self) { group in
            for (index, probe) in chains.enumerated() {
                group.addTask { (index, await probe()) }
            }
            // results[i] missing = still pending; .some(nil) = completed+failed.
            var results: [Int: String?] = [:]
            for await (index, url) in group {
                results[index] = url
                // Walk priorities from the top: stop at the first still-pending
                // chain; the first completed SUCCESS above that wins.
                for j in 0..<chains.count {
                    guard let completed = results[j] else { break }   // j pending — can't decide past it
                    if let winner = completed {
                        group.cancelAll()
                        return winner
                    }
                }
            }
            return nil   // every chain completed without a success
        }
    }

    /// Tier-one cascade for one connection: URLs both the API and the players
    /// accept. The advertised URI first. For an https plex.direct connection
    /// whose name fails (router DNS-rebinding protection refuses plex.direct
    /// names that resolve to private IPs, GitHub #224), plain HTTP to the raw
    /// address when local, which works whenever Secure connections is
    /// Preferred. For an http connection, a plex.direct URL built from the
    /// hash in the server's certificate.
    private func probePlayable(_ connection: PlexConnection, expecting expectedID: String?) async -> String? {
        if await testConnection(connection.uri, expecting: expectedID) != nil {
            return connection.uri
        }
        AppLog.plexAuth.error("Connection failed: \(SensitiveDataRedactor.redact(connection.uri))")

        let host = connection.IPv6 ? "[\(connection.address)]" : connection.address
        guard connection.protocolType == "http" else {
            guard connection.local else { return nil }
            let rawHTTP = "http://\(host):\(connection.port)"
            AppLog.plexAuth.info("Trying raw-address fallback: \(SensitiveDataRedactor.redact(rawHTTP))")
            return await testConnection(rawHTTP, expecting: expectedID) != nil ? rawHTTP : nil
        }

        let (_, certHash) = await testConnectionWithCertExtraction(
            "https://\(host):\(connection.port)"
        )
        guard let hash = certHash else { return nil }
        let plexDirectURI = buildPlexDirectURL(
            address: connection.address,
            port: connection.port,
            subdomainHash: hash
        )
        if await testConnection(plexDirectURI, expecting: expectedID) != nil {
            return plexDirectURI
        }
        AppLog.plexAuth.error("plex.direct failed: \(SensitiveDataRedactor.redact(plexDirectURI))")
        return nil
    }

    /// Tier-two probe: HTTPS to the raw address. It passes only because
    /// PlexCertificateDelegate trusts the mismatched cert; FFmpeg, AVPlayer
    /// and the HLS preflight have no such override, so this URL browses and
    /// plays nothing (GitHub #314). It exists for servers that require secure
    /// connections behind a router that blocks plex.direct, where browsing
    /// beats no connection at all.
    private func probeRawHTTPS(_ connection: PlexConnection, expecting expectedID: String?) async -> String? {
        let host = connection.IPv6 ? "[\(connection.address)]" : connection.address
        let rawHTTPS = "https://\(host):\(connection.port)"
        AppLog.plexAuth.info("Trying raw-address fallback: \(SensitiveDataRedactor.redact(rawHTTPS))")
        return await testConnection(rawHTTPS, expecting: expectedID) != nil ? rawHTTPS : nil
    }

    /// Whether a persisted URL plausibly belongs to `server`: its host:port
    /// matches one of the server's advertised connections (http or https), or
    /// the URL embeds the server's machineIdentifier (plex.direct form).
    private func urlBelongs(_ urlString: String, to server: PlexDevice) -> Bool {
        if let machineId = server.machineIdentifier, urlString.contains(machineId) {
            return true
        }
        guard let url = URL(string: urlString), let host = url.host else { return false }
        let port = url.port
        for connection in server.connections ?? [] {
            if connection.address == host && connection.port == port { return true }
            if let connURL = URL(string: connection.uri),
               connURL.host == host, connURL.port == port {
                return true
            }
        }
        return false
    }

    /// Score a connection for sorting (higher = better)
    /// Note: When server.httpsRequired=true, findBestConnection() tries plex.direct first
    /// Priority for initial sorting: Local non-relay > Remote > Relay
    /// - Local prefers HTTP (fastest when secure connections not required)
    /// - For httpsRequired servers, plex.direct is tried first (valid TLS for playback)
    private func connectionScore(_ connection: PlexConnection) -> Int {
        var score = 0

        // Prefer non-relay (direct connections)
        if !connection.relay { score += 1000 }

        // Prefer local connections
        if connection.local {
            score += 500
            // For local: prefer HTTP (avoids certificate issues), unless the app prefers TLS
            if (connection.protocolType == "http") != Self.prefersSecureLocalConnections { score += 50 }
            // Docker's bridge range is also a normal LAN range (#510), so it is probed
            // after the server's other local addresses.
            if Self.looksLikeDockerBridge(connection.address) { score -= 100 }
        } else {
            // For remote: prefer HTTPS (required by ATS)
            if connection.protocolType == "https" { score += 100 }
            // plex.direct domains are reliable for remote access
            if connection.address.contains(".plex.direct") { score += 50 }
        }

        return score
    }

    /// Build a plex.direct URL for a valid-TLS endpoint.
    /// Format: https://<ip-with-dashes>.<subdomainHash>.plex.direct:<port>
    /// `subdomainHash` MUST be the server's plex.direct certificate hash (the
    /// label in the wildcard cert CN), NOT the machineIdentifier — those differ
    /// (e.g. cert hash is 32 hex chars, machineIdentifier is a 40-char SHA-1).
    /// Callers obtain it by extracting it from the server's TLS certificate.
    private func buildPlexDirectURL(address: String, port: Int, subdomainHash: String) -> String {
        let ipWithDashes = address.replacingOccurrences(of: ".", with: "-")
        return "https://\(ipWithDashes).\(subdomainHash).plex.direct:\(port)"
    }

    /// Loopback names the server's own machine, never a path from this device.
    nonisolated static func isLoopbackAddress(_ address: String) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(address)
    }

    /// Docker's default bridge range. It is also a normal LAN range (#510), so such an address is
    /// probed like any other, only after the server's other local addresses.
    nonisolated static func looksLikeDockerBridge(_ address: String) -> Bool {
        (17...31).contains { address.hasPrefix("172.\($0).") }
    }

    /// Whether playback can use this URL directly: not relay, and not HTTPS
    /// to a bare IP literal (a cert the players reject). plex.direct names
    /// and plain HTTP qualify.
    static func isPlayableDirectURL(_ urlString: String) -> Bool {
        guard let components = URLComponents(string: urlString),
              let host = components.host else { return false }
        if PlexRelay.isRelayURL(urlString) { return false }
        guard components.scheme == "https" else { return true }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isIPv4 = bare.split(separator: ".", omittingEmptySubsequences: false)
            .map { UInt8($0) != nil }.allSatisfy { $0 }
            && bare.split(separator: ".").count == 4
        let isIPLiteral = isIPv4 || bare.contains(":")
        return !isIPLiteral
    }

    /// Probes `urlString/identity` WITHOUT a token and returns the server's
    /// machineIdentifier, or nil when unreachable or (given `expectedID`) a
    /// different server. PMS answers /identity unauthenticated, so the token
    /// never reaches a host that has not proved which server it is.
    private func testConnection(_ urlString: String, expecting expectedID: String?) async -> String? {
        guard let url = URL(string: "\(urlString)/identity") else { return nil }

        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 5.0
            request.addValue("application/json", forHTTPHeaderField: "Accept")

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 5.0
            config.timeoutIntervalForResource = 5.0

            let session = URLSession(configuration: config, delegate: PlexCertificateDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else { return nil }
            guard (200...299).contains(httpResponse.statusCode) else {
                return nil
            }
            guard let identity = Self.machineIdentifier(fromIdentity: data) else {
                return nil
            }
            if let expectedID, identity != expectedID {
                AppLog.plexAuth.error("A different server answered, skipping it")
                return nil
            }
            return identity
        } catch {
            AppLog.plexAuth.error("Connection test error: \(error.localizedDescription)")
            return nil
        }
    }

    /// `http://<ip>:<port>` for a plex.direct URL naming a LAN address, else nil.
    /// With no internet the router cannot resolve plex.direct names.
    nonisolated static func lanFallbackURL(for urlString: String) -> String? {
        guard let components = URLComponents(string: urlString), let host = components.host,
              let address = ServerLocation.plexDirectAddress(host.lowercased()),
              ServerLocation.isPrivateAddress(address) else { return nil }
        let literal = address.contains(":") ? "[\(address)]" : address
        return "http://\(literal):\(components.port ?? 32400)"
    }

    /// Without plex.tv there is no connection list, so the saved plex.direct URL's own address
    /// is the only candidate. It must answer as the saved server before it is sent the token.
    private func adoptLANAddressWithoutPlexTV(from currentURL: String, expecting savedID: String?) async -> Bool {
        guard let savedID, let lanURL = Self.lanFallbackURL(for: currentURL),
              await testConnection(lanURL, expecting: savedID) != nil,
              await serverAcceptsToken(selectedServerToken, at: lanURL) else { return false }
        AppLog.plexAuth.notice("plex.tv unreachable, using the server's LAN address")
        selectedServerURL = lanURL
        userDefaults.set(lanURL, forKey: serverURLKey)
        isConnected = true
        connectionError = nil
        state = .authenticated
        return true
    }

    /// False only on an explicit 401/403 from a server already proven to be the right one.
    func serverAcceptsToken(_ token: String?, at urlString: String) async -> Bool {
        guard let token, let url = URL(string: "\(urlString)/") else { return true }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await PlexCertificateDelegate.session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return true }
        return status != 401 && status != 403
    }

    /// `MediaContainer.machineIdentifier` from an /identity body (JSON, or XML from older servers).
    nonisolated static func machineIdentifier(fromIdentity data: Data) -> String? {
        struct Identity: Decodable {
            struct Container: Decodable { let machineIdentifier: String? }
            let MediaContainer: Container
        }
        if let id = (try? JSONDecoder().decode(Identity.self, from: data))?.MediaContainer.machineIdentifier {
            return id.isEmpty ? nil : id
        }
        guard let text = String(data: data, encoding: .utf8),
              let range = text.range(of: #"machineIdentifier="([^"]+)""#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst("machineIdentifier=\"".count).dropLast())
    }

    /// Test connection and extract plex.direct hash from certificate if it fails
    /// Returns (success, extractedHash) where extractedHash is the plex.direct hash from the cert
    private func testConnectionWithCertExtraction(_ urlString: String) async -> (Bool, String?) {
        guard let url = URL(string: "\(urlString)/identity") else {
            return (false, nil)
        }

        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 5.0
            request.addValue("application/json", forHTTPHeaderField: "Accept")

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 5.0
            config.timeoutIntervalForResource = 5.0

            let session = URLSession(configuration: config, delegate: PlexCertificateDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let (_, response) = try await session.data(for: request)

            if let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode) {
                return (true, nil)
            }
            return (false, nil)
        } catch {
            AppLog.plexAuth.error("Connection test error: \(error.localizedDescription)")

            // Try to extract plex.direct hash from certificate error
            let nsError = error as NSError
            if nsError.code == -1200 || nsError.code == -9802 { // SSL errors
                if let certHash = extractPlexDirectHash(from: nsError) {
                    return (false, certHash)
                }
            }
            return (false, nil)
        }
    }

    /// Extract the plex.direct hash from an SSL certificate error
    /// The certificate subject contains: *.HASH.plex.direct
    private func extractPlexDirectHash(from error: NSError) -> String? {
        // Look in the error's userInfo for certificate chain info
        let errorString = error.description

        // Pattern: *.HASH.plex.direct where HASH is 32 hex chars
        let pattern = #"\*\.([a-f0-9]{32})\.plex\.direct"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }

        let range = NSRange(errorString.startIndex..., in: errorString)
        if let match = regex.firstMatch(in: errorString, range: range),
           let hashRange = Range(match.range(at: 1), in: errorString) {
            return String(errorString[hashRange])
        }

        return nil
    }

    /// Sign out and clear credentials
    func signOut() {
        pollingTask?.cancel()
        pollingTask = nil

        authToken = nil
        username = nil
        userThumbURL = nil
        selectedServer = nil
        selectedServerURL = nil
        selectedServerToken = nil
        isConnected = true  // Reset to default
        connectionError = nil

        // Clear tokens from Keychain (secure storage)
        KeychainHelper.delete(keychainTokenKey)
        KeychainHelper.delete(keychainServerTokenKey)
        PlexProfileSession.delete()

        // Clear non-sensitive data from UserDefaults
        userDefaults.removeObject(forKey: PlexProfileSession.contentUserIDKey)
        userDefaults.removeObject(forKey: accountUserIDKey)
        userDefaults.removeObject(forKey: usernameKey)
        userDefaults.removeObject(forKey: userThumbKey)
        userDefaults.removeObject(forKey: serverURLKey)
        userDefaults.removeObject(forKey: serverNameKey)
        userDefaults.removeObject(forKey: serverMachineIDKey)
        userDefaults.removeObject(forKey: hasPersistedSessionKey)

        // Clear any legacy tokens that might still exist
        userDefaults.removeObject(forKey: legacyTokenKey)
        userDefaults.removeObject(forKey: legacyServerTokenKey)

        // Clear user profile selection
        PlexUserProfileManager.shared.reset()

        // Clear cached library / hub / metadata content from the previous
        // session. Without this, after a sign-out + sign-in to a different
        // server (or even the same one), the user sees the previous
        // session's cached hubs and libraries until fresh fetches replace
        // them — visually confusing on a multi-server account because the
        // UI labels the connection with the new server while showing the
        // previous server's content.
        Self.onSignedOut?()

        state = .idle
    }

    /// Reset error state
    func reset() {
        pollingTask?.cancel()
        pollingTask = nil
        state = .idle
    }

    // MARK: - Content Token

    /// The account's own token for the selected server.
    private var accountServerToken: String? {
        KeychainHelper.get(keychainServerTokenKey) ?? authToken
    }

    /// Who the stored state lets load content: the account, the saved profile, or nobody yet.
    private var storedContent: PlexProfileSession.Content {
        PlexProfileSession.content(
            accountToken: authToken,
            savedUserID: userDefaults.object(forKey: PlexProfileSession.savedUserIDKey) as? Int,
            session: PlexProfileSession.load(),
            everResolved: userDefaults.object(forKey: PlexProfileSession.contentUserIDKey) != nil)
    }

    /// Signed in with a server, but content waits for a Home profile to be entered.
    var isContentWithheld: Bool {
        isAuthenticated && selectedServerToken == nil
    }

    /// The profile in use was entered with a PIN, so the next launch starts locked.
    var relocksOnLaunch: Bool { storedContent == .withheld }

    /// The account token for account-level content (Watchlist, favourite channels),
    /// only while the account itself is the profile in use.
    var accountContentToken: String? {
        guard selectedServerToken != nil,
              userDefaults.integer(forKey: PlexProfileSession.contentUserIDKey) == 0 else { return nil }
        return authToken
    }

    /// Whether a Home user is the signed-in account itself, not another profile in its Home.
    func isAccount(_ user: PlexHomeUser) -> Bool {
        PlexProfileSession.isAccount(userID: user.id, admin: user.admin,
                                     accountUserID: userDefaults.object(forKey: accountUserIDKey) as? Int)
    }

    /// An install from before the account's id was kept learns it on the next profile fetch.
    func loadAccountUserIDIfNeeded() async {
        if userDefaults.object(forKey: accountUserIDKey) == nil { await fetchUserInfo() }
    }

    /// Whether content is loading with this profile's own token, not the account's.
    func isUsingToken(of user: PlexHomeUser) -> Bool {
        selectedServerToken != nil && !isAccount(user)
            && userDefaults.integer(forKey: PlexProfileSession.contentUserIDKey) == user.id
    }

    /// Installs a Home profile's server token. Returns true when content now
    /// belongs to a different user than the one it was loaded and cached for.
    func enterProfile(_ user: PlexHomeUser, serverToken: String, usedPin: Bool) -> Bool {
        guard let authToken else { return false }
        let isAccount = isAccount(user)
        let access = PlexProfileSession.access(isAccount: isAccount, usedPin: usedPin, serverToken: serverToken)
        PlexProfileSession(userID: user.id, accountToken: authToken, access: access).save()
        if selectedServerToken != serverToken { selectedServerToken = serverToken }
        return setContentOwner(isAccount ? 0 : user.id)
    }

    /// The account's own profile could not be entered through plex.tv: content
    /// keeps the account's server token. Before a server is chosen it only records that.
    func useAccountServerToken(for account: PlexHomeUser) -> Bool {
        guard let authToken else { return false }
        PlexProfileSession(userID: account.id, accountToken: authToken, access: .account).save()
        if selectedServerToken == nil, selectedServerURL != nil { selectedServerToken = accountServerToken }
        return setContentOwner(0)
    }

    /// plex.tv could not be asked about a saved profile this build has never
    /// resolved: run on the account's token, as that install did before. Returns
    /// true when it installed the token.
    func useAccountTokenWhileUnresolved() -> Bool {
        guard isContentWithheld, storedContent == .unresolved else { return false }
        selectedServerToken = accountServerToken
        return selectedServerToken != nil
    }

    /// Locks content until the saved profile is entered through plex.tv. The
    /// account's token is never the fallback.
    func withholdContent() {
        selectedServerToken = nil
        guard let authToken,
              let userID = userDefaults.object(forKey: PlexProfileSession.savedUserIDKey) as? Int else { return }
        PlexProfileSession(userID: userID, accountToken: authToken, access: .withheld).save()
        // Resolved from here on: with no session (a failed Keychain write) it stays
        // withheld, and the never-resolved fallback to the account is closed.
        if userDefaults.object(forKey: PlexProfileSession.contentUserIDKey) == nil {
            userDefaults.set(0, forKey: PlexProfileSession.contentUserIDKey)
        }
    }

    private func setContentOwner(_ userID: Int) -> Bool {
        let previous = userDefaults.integer(forKey: PlexProfileSession.contentUserIDKey)
        userDefaults.set(userID, forKey: PlexProfileSession.contentUserIDKey)
        return previous != userID
    }

    /// Stores the account's token for the selected server, and makes it the
    /// content token only while the account is the profile in use.
    private func adoptAccountServerToken(_ token: String?, serverChanged: Bool) async {
        if let token {
            KeychainHelper.set(token, forKey: keychainServerTokenKey)
        }
        if storedContent == .account {
            selectedServerToken = token
        } else if serverChanged {
            // The profile's token is for the old server: enter it again on this one.
            withholdContent()
            await PlexUserProfileManager.shared.reapplySelectedProfile()
        }
    }

    /// Check if currently authenticated (has valid credentials)
    var isAuthenticated: Bool {
        authToken != nil && selectedServerURL != nil
    }

    /// Check if user has saved Plex credentials (for showing cached content even when offline)
    var hasCredentials: Bool {
        authToken != nil && userDefaults.string(forKey: serverURLKey) != nil
    }

    /// Get saved server name
    var savedServerName: String? {
        userDefaults.string(forKey: serverNameKey)
    }

    /// Verify current connection and re-select if needed
    /// Call this on app launch to ensure we have a working server connection
    func verifyAndFixConnection() async {
        guard let token = authToken else { return }

        // If we have no server URL, fetch servers and select one
        if selectedServerURL == nil {
            do {
                let servers = try await networkManager.getServers(authToken: token)
                if servers.count == 1 {
                    // Await server selection to ensure URL is set before returning
                    await selectServer(servers[0])
                } else if servers.count > 1 {
                    state = .selectingServer(servers: servers)
                }
            } catch {
                AppLog.plexAuth.error("Failed to fetch servers: \(SensitiveDataRedactor.redact("\(error)"))")
                isConnected = false
                connectionError = "Unable to reach Plex. Check your network connection."
            }
            return
        }

        // Test current connection using the saved server token
        guard let currentURL = selectedServerURL else { return }

        let savedID = userDefaults.string(forKey: serverMachineIDKey)
        // The probe carries no token, so ask once with it: a token the server stopped
        // accepting is refreshed by the re-selection below.
        if let identity = await testConnection(currentURL, expecting: savedID),
           await serverAcceptsToken(selectedServerToken, at: currentURL) {
            // Versions before 0.85 saved no ID; the URL they trusted names it.
            if savedID == nil { userDefaults.set(identity, forKey: serverMachineIDKey) }
            isConnected = true
            connectionError = nil

            // A remote URL still answers at home through the router's slow hairpin, and
            // only a re-probe moves it back to the local connection (launch does this too).
            if ServerLocation.classify(currentURL) == .remote {
                await upgradeConnectionIfBetterExists(from: currentURL)
            }

            // Fetch home users for profile switching (if not already loaded)
            if !PlexUserProfileManager.shared.hasLoadedProfiles {
                await PlexUserProfileManager.shared.fetchHomeUsers()
            }
        } else {
            AppLog.plexAuth.error("Current connection failed")
            isConnected = false
            connectionError = "Cannot connect to Plex server"

            // Try to find a better connection without clearing credentials
            // This allows cached content to still be shown.
            //
            // Match the saved server by URL first, then by saved name as a
            // fallback (Plex occasionally rotates a server's connection
            // URIs, which breaks URL-matching while the name stays stable).
            // If neither identifies the saved server, leave selection alone
            // — the prior `?? servers.first` fallback silently swapped users
            // to whichever server happened to be first in the account's
            // server list, which on a multi-server account (e.g. own + shared)
            // could pull them onto the wrong server entirely.
            do {
                let servers = try await networkManager.getServers(authToken: token)
                let savedName = savedServerName
                let matchedServer = servers.first(where: { server in
                    server.connections?.contains { $0.uri == currentURL } == true
                }) ?? (savedName.flatMap { name in
                    servers.first(where: { $0.name == name })
                })
                if let currentServer = matchedServer {
                    // Try to find a working connection on this server
                    if let workingURL = await findBestConnection(for: currentServer) {
                        selectedServerURL = workingURL
                        userDefaults.set(selectedServerURL, forKey: serverURLKey)
                        userDefaults.set(currentServer.name, forKey: serverNameKey)
                        userDefaults.set(currentServer.machineIdentifier, forKey: serverMachineIDKey)

                        // Same server at a new address: a profile's own token still holds.
                        await adoptAccountServerToken(currentServer.accessToken ?? authToken, serverChanged: false)

                        isConnected = true
                        connectionError = nil
                        state = .authenticated
                    }
                }
            } catch {
                AppLog.plexAuth.error("Failed to fetch servers for re-selection: \(SensitiveDataRedactor.redact("\(error)"))")
                if await adoptLANAddressWithoutPlexTV(from: currentURL, expecting: savedID) { return }
                // Keep existing credentials - just mark as not connected
                // User can still see cached content
            }
        }
    }

    // MARK: - Private Methods

    private func startPollingForAuth(pinId: Int) {
        pollingTask?.cancel()

        pollingTask = Task {
            var attempts = 0
            let maxAttempts = 60 // 5 minutes (5 second intervals)

            while !Task.isCancelled && attempts < maxAttempts {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds

                    if let token = try await networkManager.checkPinAuthentication(pinId: pinId) {
                        // Successfully authenticated!
                        await handleSuccessfulAuth(token: token)
                        return
                    }

                    attempts += 1
                } catch {
                    if !Task.isCancelled {
                        state = .error(message: "Authentication check failed: \(error.localizedDescription)")
                        scheduleErrorDismissal()
                    }
                    return
                }
            }

            if !Task.isCancelled {
                state = .error(message: "PIN expired. Please try again.")
                scheduleErrorDismissal()
            }
        }
    }

    private func handleSuccessfulAuth(token: String) async {
        authToken = token
        KeychainHelper.set(token, forKey: keychainTokenKey)
        // Mark this install as having a persisted session so a later reinstall
        // can detect stale Keychain data on first launch.
        userDefaults.set(true, forKey: hasPersistedSessionKey)

        // Fetch user info
        await fetchUserInfo()

        // Fetch home users (for profile switching)
        await PlexUserProfileManager.shared.fetchHomeUsers()

        // Fetch available servers
        await resumeServerSelection()
    }

    /// Fetch the account's servers and enter selection (or auto-select a
    /// single server). Used at the end of PIN auth AND to recover the
    /// account-linked-but-no-server state: a failed first connection used to
    /// strand users on a "Connected!" dead end with no way to retry or
    /// unlink (GitHub #224).
    func resumeServerSelection() async {
        guard let token = authToken else { return }
        do {
            let servers = try await networkManager.getServers(authToken: token)

            if servers.isEmpty {
                state = .error(message: "No Plex servers found on your account")
                scheduleErrorDismissal()
            } else if servers.count == 1 {
                // Auto-select if only one server - await to ensure connection is established
                await selectServer(servers[0])
            } else {
                // Show server selection
                state = .selectingServer(servers: servers)
            }
        } catch {
            state = .error(message: "Failed to fetch servers: \(error.localizedDescription)")
            scheduleErrorDismissal()
        }
    }

    /// Retry after a connection error without repeating the PIN link when the
    /// account is already authenticated — re-runs server selection instead.
    func retryAfterError() async {
        if authToken != nil {
            await resumeServerSelection()
        } else {
            await startPINAuthentication()
        }
    }

    private func fetchUserInfo() async {
        guard let token = authToken else { return }

        do {
            let url = URL(string: "https://plex.tv/api/v2/user")!
            let data = try await networkManager.requestData(
                url,
                headers: [
                    "X-Plex-Token": token,
                    "X-Plex-Client-Identifier": PlexAPI.clientIdentifier,
                    "Accept": "application/json"
                ]
            )

            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Which Home user is this account: the admin flag does not say.
                if let id = json["id"] as? Int {
                    userDefaults.set(id, forKey: accountUserIDKey)
                }
                if let name = json["username"] as? String ?? json["friendlyName"] as? String {
                    username = name
                    userDefaults.set(name, forKey: usernameKey)
                }
                // The account avatar comes back in the same payload; keep it
                // so hosts can show the signed-in account (iOS top chrome).
                if let thumb = json["thumb"] as? String, let url = URL(string: thumb) {
                    userThumbURL = url
                    userDefaults.set(thumb, forKey: userThumbKey)
                }
            }
        } catch {
            // Non-critical error, just log it
            AppLog.plexAuth.error("Failed to fetch user info: \(SensitiveDataRedactor.redact("\(error)"))")
        }
    }

    private func scheduleErrorDismissal() {
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds
            if case .error = state {
                state = .idle
            }
        }
    }
}

// MARK: - Auth URL Helper

extension PlexAuthManager {
    /// Get the URL for users to authenticate via browser
    var authURL: URL? {
        guard case .waitingForPIN(let code, _) = state else { return nil }

        var components = URLComponents(string: "https://app.plex.tv/auth")!
        components.fragment = "?clientID=\(PlexAPI.clientIdentifier)&code=\(code)&context[device][product]=Reprise"
        return components.url
    }
}

// MARK: - Certificate Delegate for Connection Testing

/// URLSession delegate that trusts self-signed certificates for Plex servers
nonisolated final class PlexCertificateDelegate: NSObject, URLSessionTaskDelegate {
    /// For Plex server requests made outside `PlexNetworkManager`.
    static let session = URLSession(
        configuration: .default, delegate: PlexCertificateDelegate(), delegateQueue: nil)

    /// Origins whose certificate is accepted without system trust: IPv4 literals,
    /// plex.direct names, and the default Plex port. Playback asks the same
    /// question, so a URL that browses also plays (#314, #337).
    static func trustsUnverifiedCertificate(for space: URLProtectionSpace) -> Bool {
        let host = space.host
        let isIPAddress = host.range(of: #"^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$"#, options: .regularExpression) != nil
        return isIPAddress || host.hasSuffix(".plex.direct") || space.port == 32400
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if Self.trustsUnverifiedCertificate(for: challenge.protectionSpace) {
            let credential = URLCredential(trust: serverTrust)
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// A redirect keeps the Plex token only on the same host, and never from HTTPS to HTTP.
    static func redirected(_ request: URLRequest, from source: URL?) -> URLRequest {
        guard let target = request.url else { return request }
        let sameHost = source?.host?.lowercased() == target.host?.lowercased()
        let downgrade = source?.scheme == "https" && target.scheme != "https"
        guard !sameHost || downgrade else { return request }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "X-Plex-Token")
        if var parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
           parts.queryItems?.contains(where: { $0.name == "X-Plex-Token" }) == true {
            parts.queryItems?.removeAll { $0.name == "X-Plex-Token" }
            if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
            request.url = parts.url
        }
        return request
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirected(request, from: response.url))
    }
}
