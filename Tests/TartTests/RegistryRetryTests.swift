import Foundation
import Network
import XCTest
@testable import tart

final class RegistryRetryTests: XCTestCase {
  private var server: FlakyRegistry!
  private var registry: Registry!

  override func setUp() async throws {
    try await super.setUp()

    server = try FlakyRegistry()
    let port = try await server.start()
    registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])
  }

  override func tearDown() async throws {
    server.stop()

    try await super.tearDown()
  }

  func testTransientStatusCodesAreRetried() async throws {
    let blob = Data("blob".utf8)
    let digest = try await registry.pushBlob(fromData: blob)
    _ = server.takeRequests()

    for code in [408, 429, 500, 502, 503, 504] {
      server.fail("GET /blobs/", with: [code])

      var pulledBlob = Data()
      try await registry.pullBlob(digest) { pulledBlob.append($0) }

      XCTAssertEqual(pulledBlob, blob)
      XCTAssertEqual(server.takeRequests(), ["GET /blobs/", "GET /blobs/"], "HTTP \(code)")
    }
  }

  func testPermanentStatusCodesAreNotRetried() async throws {
    for code in [400, 403, 404, 501] {
      server.fail("GET /blobs/", with: [code])

      await assertFails(with: code) {
        try await registry.pullBlob(Digest.hash(Data())) { _ in }
      }
      XCTAssertEqual(server.takeRequests(), ["GET /blobs/"])
    }
  }

  func testGivesUpWhenRegistryStaysUnavailable() async throws {
    server.fail("GET /manifests/", with: Array(repeating: 503, count: 100))

    await assertFails(with: 503) {
      _ = try await registry.pullManifest(reference: "latest")
    }
    XCTAssertEqual(server.takeRequests().count, 5)
  }

  func testCancellationStopsRetrying() async throws {
    let registry = registry!
    server.fail("GET /manifests/", with: Array(repeating: 503, count: 100))

    // Hold the first response until the pull is cancelled
    let requestReceived = expectation(description: "the registry received a request")
    let cancelled = DispatchSemaphore(value: 0)
    server.beforeNextResponse {
      requestReceived.fulfill()
      cancelled.wait()
    }

    let task = Task {
      _ = try await registry.pullManifest(reference: "latest")
    }
    await fulfillment(of: [requestReceived], timeout: 10)
    task.cancel()
    cancelled.signal()

    do {
      try await task.value
      XCTFail("a cancelled pull should fail")
    } catch is CancellationError {
      XCTAssertEqual(server.takeRequests().count, 1)
    }
  }

  func testManifestIsRetried() async throws {
    let manifest = OCIManifest(config: OCIManifestConfig(size: 1, digest: "sha256:config"), layers: [])
    server.fail("PUT /manifests/", with: [503])
    server.fail("GET /manifests/", with: [503])

    _ = try await registry.pushManifest(reference: "latest", manifest: manifest)
    let (pulledManifest, _) = try await registry.pullManifest(reference: "latest")

    XCTAssertEqual(pulledManifest, manifest)
    XCTAssertEqual(server.takeRequests(), ["PUT /manifests/", "PUT /manifests/", "GET /manifests/", "GET /manifests/"])
  }

  func testBlobCheckIsRetried() async throws {
    server.fail("HEAD /blobs/", with: [503])

    let exists = try await registry.blobExists(Digest.hash(Data()))

    XCTAssertFalse(exists)
    XCTAssertEqual(server.takeRequests(), ["HEAD /blobs/", "HEAD /blobs/"])
  }

  func testFailedUploadStartsOver() async throws {
    let blob = Data("blob".utf8)

    for failingRequest in ["POST /uploads/", "PUT /uploads/"] {
      server.fail(failingRequest, with: [503])

      let digest = try await registry.pushBlob(fromData: blob)

      XCTAssertEqual(server.takeBlobs(), [digest: blob], failingRequest)
      XCTAssertEqual(server.takeRequests().filter { $0 == "POST /uploads/" }.count, 2, failingRequest)
    }
  }

  func testFailedChunkedUploadStartsOver() async throws {
    // Three chunks, the registry stores the second one and responds with an error
    let blob = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 / 1000) })
    server.fail("PATCH /uploads/", with: [nil, 503], afterStoring: true)

    let digest = try await registry.pushBlob(fromData: blob, chunkSizeMb: 1)

    XCTAssertEqual(server.takeBlobs(), [digest: blob])
    XCTAssertEqual(server.takeRequests(), [
      "POST /uploads/", "PATCH /uploads/", "PATCH /uploads/", "HEAD /blobs/",
      "POST /uploads/", "PATCH /uploads/", "PATCH /uploads/", "PUT /uploads/",
    ])
  }

  func testStoredBlobIsNotUploadedAgain() async throws {
    let blob = Data("blob".utf8)
    server.fail("PUT /uploads/", with: [504], afterStoring: true)

    let digest = try await registry.pushBlob(fromData: blob)

    XCTAssertEqual(server.takeBlobs(), [digest: blob])
    XCTAssertEqual(server.takeRequests(), ["POST /uploads/", "PUT /uploads/", "HEAD /blobs/"])
  }

  func testTokenRequestIsRetried() async throws {
    server.requireToken()
    server.fail("GET /token", with: [503])

    let exists = try await registry.blobExists(Digest.hash(Data()))

    XCTAssertFalse(exists)
    XCTAssertEqual(server.takeRequests(), ["HEAD /blobs/", "GET /token", "HEAD /blobs/", "GET /token", "HEAD /blobs/"])
  }

  func testInterruptedDiskLayerIsResumedAfterTransientStatusCode() async throws {
    // Exceed Fetcher's 16 MiB buffer so the interrupted response delivers a prefix
    let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
    defer { try? random.close() }
    let disk = try XCTUnwrap(random.read(upToCount: 20 * 1024 * 1024))
    let diskURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let pulledDiskURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: diskURL)
      try? FileManager.default.removeItem(at: pulledDiskURL)
    }
    try disk.write(to: diskURL)

    let layers = try await DiskV2.push(diskURL: diskURL, mediaType: diskV2MediaType, registry: registry,
                                       chunkSizeMb: 0, concurrency: 1, progress: Progress())
    _ = server.takeRequests()

    // The connection drops after 17 MiB, and the request for the rest gets an error first
    server.interruptBlobs(after: 17 * 1024 * 1024)
    server.fail("GET /blobs/ from an offset", with: [503])
    try await DiskV2.pull(registry: registry, diskLayers: layers, diskURL: pulledDiskURL, concurrency: 1, progress: Progress())

    XCTAssertEqual(try Data(contentsOf: pulledDiskURL), disk)
    // Transport retries can repeat the first request
    XCTAssertEqual(server.takeRequests().suffix(3), ["GET /blobs/", "GET /blobs/ from an offset", "GET /blobs/ from an offset"])
  }

  private func assertFails(with expectedCode: Int, _ operation: () async throws -> Void) async {
    do {
      try await operation()
      XCTFail("HTTP \(expectedCode) should be reported")
    } catch RegistryError.UnexpectedHTTPStatusCode(_, let code, _) {
      XCTAssertEqual(code, expectedCode)
    } catch {
      XCTFail("unexpected error: \(error)")
    }
  }
}

/// An in-memory registry that can respond to the chosen requests with errors.
private final class FlakyRegistry {
  private typealias Response = (code: Int, headers: [String: String], body: Data)

  private let listener: NWListener
  private let queue = DispatchQueue(label: "registry-retry-test")

  private var blobs: [String: Data] = [:]
  private var manifests: [String: Data] = [:]
  private var uploads: [String: Data] = [:]

  private var requests: [String] = []
  private var failures: [String: (codes: [Int?], afterStoring: Bool)] = [:]
  private var responseHook: (() -> Void)?
  private var interruptBlobAfter: Int?
  private var tokenRequired = false

  init() throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
  }

  /// Responds to the next requests of this kind with the given status codes, or normally in case of nil.
  func fail(_ request: String, with codes: [Int?], afterStoring: Bool = false) {
    queue.sync { failures[request] = (codes, afterStoring) }
  }

  func beforeNextResponse(_ hook: @escaping () -> Void) {
    queue.sync { responseHook = hook }
  }

  /// Closes the connection early, except when a blob is requested from an offset.
  func interruptBlobs(after bytes: Int) {
    queue.sync { interruptBlobAfter = bytes }
  }

  func requireToken() {
    queue.sync { tokenRequired = true }
  }

  func takeRequests() -> [String] {
    queue.sync {
      defer { requests = [] }
      return requests
    }
  }

  func takeBlobs() -> [String: Data] {
    queue.sync {
      defer { blobs = [:] }
      return blobs
    }
  }

  func start() async throws -> UInt16 {
    try await withCheckedThrowingContinuation { continuation in
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          self.listener.stateUpdateHandler = nil
          continuation.resume(returning: self.listener.port!.rawValue)
        case .failed(let error):
          self.listener.stateUpdateHandler = nil
          continuation.resume(throwing: error)
        default:
          break
        }
      }
      listener.newConnectionHandler = { connection in
        connection.start(queue: self.queue)
        self.receiveHead(connection, buffered: Data())
      }
      listener.start(queue: queue)
    }
  }

  func stop() {
    listener.newConnectionHandler = nil
    listener.cancel()
  }

  private func receiveHead(_ connection: NWConnection, buffered: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
      let received = buffered + (data ?? Data())
      guard let headEnd = received.range(of: Data("\r\n\r\n".utf8)) else {
        if error != nil || complete { connection.cancel() }
        else { self.receiveHead(connection, buffered: received) }
        return
      }

      let lines = String(decoding: received[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        let parts = line.split(separator: ":", maxSplits: 1)
        headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
      }

      let body = Data(received[headEnd.upperBound...])
      let remaining = (headers["content-length"].flatMap { Int($0) } ?? 0) - body.count
      if remaining <= 0 {
        self.respond(connection, lines[0], headers, body)
        return
      }

      connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, _, _ in
        self.respond(connection, lines[0], headers, body + (data ?? Data()))
      }
    }
  }

  private func respond(_ connection: NWConnection, _ requestLine: String, _ headers: [String: String], _ body: Data) {
    let method = String(requestLine.split(separator: " ")[0])
    let url = URLComponents(string: String(requestLine.split(separator: " ")[1]))!
    let kind = ["/uploads/", "/blobs/", "/manifests/"].first { url.path.contains($0) } ?? url.path
    let request = "\(method) \(kind)" + (headers["range"] == nil ? "" : " from an offset")
    requests.append(request)

    responseHook?()
    responseHook = nil

    var failureCode: Int?
    if failures[request]?.codes.isEmpty == false {
      failureCode = failures[request]!.codes.removeFirst()
    }

    var response: Response
    if let failureCode {
      if failures[request]!.afterStoring {
        _ = handle(method, kind, url, headers, body)
      }
      response = (failureCode, [:], Data("injected".utf8))
    } else {
      response = handle(method, kind, url, headers, body)
    }

    response.headers["Content-Length"] = String(response.body.count)
    response.headers["Connection"] = "close"
    if request == "GET /blobs/", failureCode == nil, let interruptBlobAfter {
      response.body = response.body.prefix(interruptBlobAfter)
    }

    let head = "HTTP/1.1 \(response.code) Status\r\n"
      + response.headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
    connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
  }

  private func handle(_ method: String, _ kind: String, _ url: URLComponents, _ headers: [String: String], _ body: Data) -> Response {
    if kind == "/token" {
      return (200, [:], Data(#"{"token": "secret"}"#.utf8))
    }
    if tokenRequired && headers["authorization"] != "Bearer secret" {
      return (401, ["WWW-Authenticate": "Bearer realm=\"http://127.0.0.1:\(listener.port!.rawValue)/token\""], Data())
    }

    let name = String(url.path.split(separator: "/").last!)

    switch "\(method) \(kind)" {
    case "PUT /manifests/":
      manifests[name] = body
      return (201, [:], Data())
    case "GET /manifests/":
      guard let manifest = manifests[name] else { return (404, [:], Data()) }
      return (200, [:], manifest)
    case "HEAD /blobs/":
      return (blobs[name] == nil ? 404 : 200, [:], Data())
    case "GET /blobs/":
      guard let blob = blobs[name] else { return (404, [:], Data()) }
      guard let range = headers["range"] else { return (200, [:], blob) }
      let rangeStart = Int(range.dropFirst("bytes=".count).split(separator: "-")[0])!
      return (206, ["Content-Range": "bytes \(rangeStart)-\(blob.count - 1)/\(blob.count)"], Data(blob[rangeStart...]))
    case "POST /uploads/":
      let id = UUID().uuidString
      uploads[id] = Data()
      return (202, ["Location": "\(url.path)\(id)"], Data())
    case "PATCH /uploads/":
      uploads[name]! += body
      return (202, ["Location": url.path], Data())
    case "PUT /uploads/":
      uploads[name]! += body
      let digest = url.queryItems?.first { $0.name == "digest" }?.value
      guard digest == Digest.hash(uploads[name]!) else { return (400, [:], Data("digest mismatch".utf8)) }
      blobs[digest!] = uploads.removeValue(forKey: name)
      return (201, ["Location": url.path], Data())
    default:
      return (405, [:], Data())
    }
  }
}
