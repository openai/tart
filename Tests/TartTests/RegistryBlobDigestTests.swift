import Compression
import Foundation
import Network
import XCTest
@testable import tart

final class RegistryBlobDigestTests: XCTestCase {
  func testPullBlobRejectsContentThatDoesNotMatchDigest() async throws {
    let expectedBlob = Data("expected blob".utf8)
    let expectedDigest = Digest.hash(expectedBlob)

    // Serves other bytes, regardless of which blob digest was requested
    let server = try BlobServer(body: Data("tampered blob".utf8))
    defer { server.stop() }
    let port = try await server.start()
    let registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])

    do {
      try await registry.pullBlob(expectedDigest) { _ in }
      XCTFail("a blob that doesn't match the requested digest should be rejected")
    } catch RegistryError.BlobDigestMismatch(let expected, let actual) {
      XCTAssertEqual(expected, expectedDigest)
      XCTAssertEqual(actual, Digest.hash(Data("tampered blob".utf8)))
    }
  }

  func testPullBlobAcceptsContentThatMatchesDigest() async throws {
    let blob = Data("genuine blob".utf8)

    let server = try BlobServer(body: blob)
    defer { server.stop() }
    let port = try await server.start()
    let registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])

    var received = Data()
    try await registry.pullBlob(Digest.hash(blob)) { received.append($0) }

    XCTAssertEqual(received, blob)
  }

  func testDiskPullAcceptsMatchingBlobAfterRetry() async throws {
    try await checkResumedDiskPull(tamper: false)
  }

  func testDiskPullRejectsTamperedBlobAfterRetry() async throws {
    try await checkResumedDiskPull(tamper: true)
  }

  private func checkResumedDiskPull(tamper: Bool) async throws {
    // Exceed Fetcher's 16 MiB buffer so the interrupted response delivers a prefix.
    let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
    defer { try? random.close() }
    let original = try XCTUnwrap(random.read(upToCount: 20 * 1024 * 1024))
    let expectedBlob = try (original as NSData).compressed(using: .lz4) as Data
    var served = original
    if tamper {
      served[served.count - 1] ^= 0xff
    }
    let servedBlob = try (served as NSData).compressed(using: .lz4) as Data

    let server = try BlobServer(body: servedBlob, interrupt: true)
    defer { server.stop() }
    let port = try await server.start()
    let registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])
    let diskURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: diskURL) }
    let layer = OCIManifestLayer(
      mediaType: diskV2MediaType,
      size: expectedBlob.count,
      digest: Digest.hash(expectedBlob),
      uncompressedSize: UInt64(original.count),
      uncompressedContentDigest: Digest.hash(original)
    )

    do {
      try await DiskV2.pull(registry: registry, diskLayers: [layer], diskURL: diskURL, concurrency: 4, progress: Progress())
      XCTAssertFalse(tamper, "a tampered layer must be rejected after resuming")
      if !tamper {
        XCTAssertEqual(try Data(contentsOf: diskURL), original)
      }
    } catch RegistryError.BlobDigestMismatch(let expected, let actual) {
      XCTAssertTrue(tamper)
      XCTAssertEqual(expected, layer.digest)
      XCTAssertEqual(actual, Digest.hash(servedBlob))
    }

    let offsets = server.requestOffsets
    // Transport retries can add requests; require a resumed request with a prefix.
    XCTAssertEqual(offsets.first, 0)
    XCTAssertGreaterThan(offsets.last ?? 0, 0)
  }
}

/// Serves the same blob for every digest, optionally interrupting the initial response.
private final class BlobServer {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "registry-blob-digest-test")
  private let body: Data
  private let interrupt: Bool
  private var offsets: [Int] = []

  var requestOffsets: [Int] { queue.sync { offsets } }

  init(body: Data, interrupt: Bool = false) throws {
    self.body = body
    self.interrupt = interrupt
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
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
        self.receive(connection, buffered: Data())
      }
      listener.start(queue: queue)
    }
  }

  func stop() {
    listener.newConnectionHandler = nil
    listener.cancel()
  }

  private func receive(_ connection: NWConnection, buffered: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
      let received = buffered + (data ?? Data())
      guard received.range(of: Data("\r\n\r\n".utf8)) != nil else {
        if error != nil || complete { connection.cancel() }
        else { self.receive(connection, buffered: received) }
        return
      }
      let request = String(decoding: received, as: UTF8.self).lowercased()
      let range = request.components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
      let offset = range.flatMap { Int($0.dropFirst("range: bytes=".count).split(separator: "-")[0]) } ?? 0
      self.offsets.append(offset)
      let status = range == nil ? "200 OK" : "206 Partial Content"
      let contentRange = range == nil ? "" : "Content-Range: bytes \(offset)-\(self.body.count - 1)/\(self.body.count)\r\n"
      let head = "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(self.body.count - offset)\r\n\(contentRange)Connection: close\r\n\r\n"
      let end = self.interrupt && range == nil ? 17 * 1024 * 1024 : self.body.count
      connection.send(content: Data(head.utf8) + self.body[offset..<end], completion: .contentProcessed { _ in connection.cancel() })
    }
  }
}
