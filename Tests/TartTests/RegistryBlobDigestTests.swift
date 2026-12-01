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
}

/// Answers every request with the same body, whichever blob was asked for.
private final class BlobServer {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "registry-blob-digest-test")
  private let body: Data

  init(body: Data) throws {
    self.body = body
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

  func stop() { listener.cancel() }

  private func receive(_ connection: NWConnection, buffered: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
      let received = buffered + (data ?? Data())
      guard received.range(of: Data("\r\n\r\n".utf8)) != nil else {
        if error != nil || complete { connection.cancel() }
        else { self.receive(connection, buffered: received) }
        return
      }
      let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(self.body.count)\r\nConnection: close\r\n\r\n"
      connection.send(content: Data(head.utf8) + self.body, completion: .contentProcessed { _ in connection.cancel() })
    }
  }
}
