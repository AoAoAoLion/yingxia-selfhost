import Foundation

/// A synced store that lives on the viewer's own server instead of iCloud key-value storage.
///
/// `CloudSync` treats a `CloudValueStore` as the place the other devices leave their copy of a key.
/// This store is that place, over HTTPS, against a small key-value server (one blob per key, one ETag
/// per blob). Swapping `NSUbiquitousKeyValueStore` for it means:
///
/// - no iCloud entitlement is needed, so a build signed with any account syncs (an iCloud-less build
///   keeps everything on one device);
/// - none of iCloud's 1 MB per-app limit;
/// - the library stays on the viewer's own server.
///
/// Merging stays where it was: `CloudSyncLedger` decides which copy of an item is newer. This store only
/// hands over the server's copy and takes a copy back, refusing a write made against a copy another
/// device has replaced since (HTTP 412) and reading that copy first instead.
///
/// Configured by build settings, like `ACCOUNTS_SERVER`: `SYNC_SERVER` and `SYNC_TOKEN` become the
/// Info.plist keys `YingxiaSyncServer` and `YingxiaSyncToken`. Without both, the app keeps using iCloud.
@MainActor public final class ServerSyncStore: CloudValueStore {
    public struct Config: Sendable {
        public var baseURL: URL
        public var token: String

        public init(baseURL: URL, token: String) {
            var url = baseURL
            while url.absoluteString.hasSuffix("/") { url = URL(string: String(url.absoluteString.dropLast())) ?? url }
            self.baseURL = url
            self.token = token
        }

        /// The server this build was made against. `qaSyncServer` and `qaSyncToken` in UserDefaults
        /// override it, which is how a Mac build can be pointed at another server without rebuilding.
        public static var bundled: Config? {
            let defaults = UserDefaults.standard
            let server = defaults.string(forKey: "qaSyncServer") ?? Bundle.main.object(forInfoDictionaryKey: "YingxiaSyncServer") as? String
            let token = defaults.string(forKey: "qaSyncToken") ?? Bundle.main.object(forInfoDictionaryKey: "YingxiaSyncToken") as? String
            guard let server, let token, !server.isEmpty, !token.isEmpty, let url = URL(string: server),
                  url.scheme == "https" || url.scheme == "http" else { return nil }
            return Config(baseURL: url, token: token)
        }
    }

    /// The store the app should sync through: the viewer's server when this build names one, iCloud
    /// otherwise, so an unconfigured build behaves exactly as before.
    public static func preferred() -> any CloudValueStore {
        guard let config = Config.bundled else { return NSUbiquitousKeyValueStore.default }
        return ServerSyncStore(config)
    }

    private let config: Config
    private let session: URLSession
    /// The server's copies, as last read. `CloudSync` reads and writes through these on the main thread.
    private var cache: [String: Data] = [:]
    private var etags: [String: String] = [:]
    /// Keys whose server copy has been read once. Writing a key before that would replace the items the
    /// server holds for it with what this device happens to know.
    private var loaded: Set<String> = []
    private var wantKeys: Set<String> = []
    private var wantPush: Set<String> = []
    private var wantsListing = false
    private var draining = false
    private var poller: Task<Void, Never>?

    /// A write made against a copy another device has replaced since it was read.
    struct Refused: Error {}

    public init(_ config: Config, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 60
            configuration.httpMaximumConnectionsPerHost = 2
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration)
        }
    }

    // MARK: - CloudValueStore

    public func data(forKey key: String) -> Data? { cache[key] }

    public func set(_ data: Data?, forKey key: String) {
        // Removals travel as a ledger record with no value, never as a missing blob.
        guard let data else { return }
        guard loaded.contains(key) else {
            // Read first: CloudSync merges again when the copy lands and pushes the merged ledger.
            wantKeys.insert(key)
            drain()
            return
        }
        cache[key] = data
        wantPush.insert(key)
        drain()
    }

    /// iCloud's `synchronize()` asks for a refresh; this asks the server what other devices changed, and
    /// keeps asking while the app is in front, since the server cannot push a notification.
    @discardableResult public func synchronize() -> Bool {
        startPolling()
        wantsListing = true
        drain()
        return true
    }

    // MARK: - Talking to the server

    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(90))
                guard let self else { return }
                self.wantsListing = true
                self.drain()
            }
        }
    }

    /// Runs the queued reads and writes one after another, so two devices' writes cannot interleave
    /// inside this app and a refused write is retried with the copy that beat it.
    private func drain() {
        guard !draining else { return }
        draining = true
        Task { [weak self] in
            guard let self else { return }
            var rounds = 0
            while rounds < 6 {
                rounds += 1
                var changed: [String] = []
                if self.wantsListing {
                    self.wantsListing = false
                    if let listed = await self.list() {
                        for (key, etag) in listed.sorted(by: { $0.key < $1.key }) where self.etags[key] != etag {
                            self.wantKeys.insert(key)
                        }
                    }
                }
                let reading = self.wantKeys
                self.wantKeys = []
                for key in reading.sorted() where await self.fetch(key: key) { changed.append(key) }
                if !changed.isEmpty { self.announce(changed) }
                let writing = self.wantPush
                self.wantPush = []
                for key in writing.sorted() {
                    guard let data = self.cache[key] else { continue }
                    do {
                        try await self.put(key: key, data: data)
                    } catch is Refused {
                        // Another device wrote this key first: read its copy, and CloudSync merges the two
                        // and pushes again.
                        self.wantKeys.insert(key)
                    } catch {
                        Diagnostics.shared.failure("sync", "upload \(key)", error)
                    }
                }
                if !self.wantsListing && self.wantKeys.isEmpty && self.wantPush.isEmpty { break }
            }
            self.draining = false
        }
    }

    private func url(_ path: String) -> URL? {
        URL(string: config.baseURL.absoluteString + path)
    }

    private func request(_ method: String, _ path: String) -> URLRequest? {
        guard let url = url(path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Keys the server holds, with the ETag each one has now.
    private func list() async -> [String: String]? {
        guard var request = request("GET", "/v1/keys") else { return nil }
        request.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let keys = payload["keys"] as? [String: String] else {
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    Diagnostics.shared.record(.warning, "sync", "listing answered \(http.statusCode)")
                }
                return nil
            }
            return keys
        } catch {
            Diagnostics.shared.failure("sync", "listing", error)
            return nil
        }
    }

    /// Reads one key. True when the copy changed here, or was read for the first time, so `CloudSync`
    /// merges again and pushes what the server was missing.
    private func fetch(key: String) async -> Bool {
        let firstRead = !loaded.contains(key)
        guard let request = request("GET", "/v1/kv/" + key) else { return false }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            switch http.statusCode {
            case 200:
                let changed = cache[key] != data
                cache[key] = data
                etags[key] = http.value(forHTTPHeaderField: "ETag")
                loaded.insert(key)
                return changed || firstRead
            case 404:
                // Nothing on the server yet: what this device holds is the whole truth for this key.
                let changed = cache[key] != nil
                cache[key] = nil
                etags[key] = nil
                loaded.insert(key)
                return changed || firstRead
            case 401:
                Diagnostics.shared.record(.warning, "sync", "the server rejected this build's token")
                return false
            default:
                Diagnostics.shared.record(.warning, "sync", "reading \(key) answered \(http.statusCode)")
                return false
            }
        } catch {
            Diagnostics.shared.failure("sync", "reading \(key)", error)
            return false
        }
    }

    private func put(key: String, data: Data) async throws {
        guard var request = request("PUT", "/v1/kv/" + key) else { throw URLError(.badURL) }
        request.httpBody = data
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let etag = etags[key] {
            request.setValue(etag, forHTTPHeaderField: "If-Match")
        } else {
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200, 204:
            etags[key] = http.value(forHTTPHeaderField: "ETag")
        case 412:
            throw Refused()
        case 401:
            Diagnostics.shared.record(.warning, "sync", "the server rejected this build's token")
            throw URLError(.userAuthenticationRequired)
        default:
            Diagnostics.shared.record(.warning, "sync", "writing \(key) answered \(http.statusCode)")
            throw URLError(.badServerResponse)
        }
    }

    /// Tells `CloudSync` that the server had newer copies, in the notification it already listens to.
    /// The name is iCloud's, but only this app observes it: the store stands in for the iCloud store, so
    /// the sync code needs no second notification name.
    private func announce(_ keys: [String]) {
        NotificationCenter.default.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: keys,
            ])
    }
}
