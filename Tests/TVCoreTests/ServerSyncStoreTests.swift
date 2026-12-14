import Foundation
import XCTest

@testable import TVCore

/// A minimal stand-in for yingxia-sync: blobs, one ETag each, the four endpoints and the 412 rule.
final class FakeSyncServer: URLProtocol {
    nonisolated(unsafe) static var blobs: [String: Data] = [:]
    nonisolated(unsafe) static var etags: [String: String] = [:]
    nonisolated(unsafe) static var nextTag = 1
    nonisolated(unsafe) static var requests: [String] = []

    static func reset() {
        blobs = [:]
        etags = [:]
        nextTag = 1
        requests = []
    }

    /// Store a copy as if another device had written it.
    @discardableResult static func seed(_ key: String, _ data: Data) -> String {
        let tag = "\"t\(nextTag)\""
        nextTag += 1
        blobs[key] = data
        etags[key] = tag
        return tag
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// URLProtocol throws NSRequestConcreteImplementation without this, which XCTest reports as a crash.
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        FakeSyncServer.requests.append("\(method) \(path)")

        func answer(_ status: Int, _ body: Data = Data(), etag: String? = nil) {
            var headers = ["Content-Length": "\(body.count)"]
            if let etag { headers["ETag"] = etag }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        }

        if path == "/v1/keys" {
            let payload = try? JSONSerialization.data(withJSONObject: ["keys": FakeSyncServer.etags])
            answer(200, payload ?? Data("{}".utf8))
            return
        }
        guard path.hasPrefix("/v1/kv/") else { answer(404, Data("{}".utf8)); return }
        let key = String(path.dropFirst("/v1/kv/".count))

        switch method {
        case "GET":
            guard let blob = FakeSyncServer.blobs[key] else { answer(404, Data("{}".utf8)); return }
            answer(200, blob, etag: FakeSyncServer.etags[key])
        case "PUT":
            let body = request.httpBody ?? Self.body(from: request.httpBodyStream)
            guard let body, !body.isEmpty else { answer(413, Data("{}".utf8)); return }
            let current = FakeSyncServer.etags[key]
            if request.value(forHTTPHeaderField: "If-None-Match") == "*", current != nil {
                answer(412, Data("{}".utf8), etag: current)
                return
            }
            if let wanted = request.value(forHTTPHeaderField: "If-Match"), wanted != current {
                answer(412, Data("{}".utf8), etag: current)
                return
            }
            let tag = FakeSyncServer.seed(key, body)
            answer(204, Data(), etag: tag)
        default:
            answer(405, Data("{}".utf8))
        }
    }

    /// URLSession turns a PUT body into a stream before a URLProtocol sees it.
    private static func body(from stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}

@MainActor
final class ServerSyncStoreTests: XCTestCase {
    override func setUp() async throws {
        FakeSyncServer.reset()
    }

    private func makeStore() -> ServerSyncStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeSyncServer.self]
        return ServerSyncStore(
            .init(baseURL: URL(string: "https://sync.test")!, token: "test-token"),
            session: URLSession(configuration: configuration))
    }

    /// The store works through a task queue, so give it a few run loop turns.
    private func settle(_ milliseconds: Int = 250) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// A fresh device must read the server before writing: what it holds is not the whole library.
    func testNothingIsWrittenBeforeTheServerCopyIsRead() async {
        let store = makeStore()
        let local = Data("local favorites".utf8)

        store.set(local, forKey: "sync.favorites")
        await settle()
        XCTAssertNil(FakeSyncServer.blobs["sync.favorites"], "a write before the first read would replace the server's copy")
        XCTAssertTrue(FakeSyncServer.requests.allSatisfy { !$0.hasPrefix("PUT") }, "no write of any kind before the read")

        store.synchronize()
        await settle()
        store.set(local, forKey: "sync.favorites")
        await settle()
        XCTAssertEqual(FakeSyncServer.blobs["sync.favorites"], local, "once read, the local copy seeds the server")
    }

    /// Another device's copy is handed to CloudSync, in the notification it already listens to.
    func testRemoteCopyArrives() async {
        FakeSyncServer.seed("sync.history", Data("remote history".utf8))
        let store = makeStore()

        var announced: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil, queue: nil) { note in
                announced += note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            }
        defer { NotificationCenter.default.removeObserver(observer) }

        store.synchronize()
        await settle()

        XCTAssertEqual(store.data(forKey: "sync.history"), Data("remote history".utf8))
        XCTAssertTrue(announced.contains("sync.history"), "CloudSync merges only when it hears about the key")
    }

    /// A write made against a copy another device has replaced is refused, and the winner is read.
    func testAStaleWriteReadsTheWinnerInsteadOfReplacingIt() async {
        FakeSyncServer.seed("sync.favorites", Data("v1".utf8))
        let store = makeStore()
        store.synchronize()
        await settle()
        XCTAssertEqual(store.data(forKey: "sync.favorites"), Data("v1".utf8))

        // The other device writes between our read and our write.
        FakeSyncServer.seed("sync.favorites", Data("v2".utf8))
        store.set(Data("mine".utf8), forKey: "sync.favorites")
        await settle(400)
        XCTAssertEqual(FakeSyncServer.blobs["sync.favorites"], Data("v2".utf8), "the refused write must not land")
        XCTAssertEqual(store.data(forKey: "sync.favorites"), Data("v2".utf8), "the winner is read back for the merge")

        // CloudSync now merges and pushes again.
        store.set(Data("merged".utf8), forKey: "sync.favorites")
        await settle()
        XCTAssertEqual(FakeSyncServer.blobs["sync.favorites"], Data("merged".utf8))
    }
}
