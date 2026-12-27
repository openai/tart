import Foundation
import Network
import XCTest
@testable import tart

final class RemoteArchiveTests: XCTestCase {
  func testErrorResponseIsNotReusedAsArchive() async throws {
    let tartHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let previousTartHome = ProcessInfo.processInfo.environment["TART_HOME"]
    setenv("TART_HOME", tartHome.path, 1)
    defer {
      if let previousTartHome { setenv("TART_HOME", previousTartHome, 1) } else { unsetenv("TART_HOME") }
      try? FileManager.default.removeItem(at: tartHome)
    }

    // An empty tar archive is two zero-filled 512-byte blocks
    let server = try ArchiveServer(responses: [
      ("404 Not Found", Data("not found".utf8)),
      ("200 OK", Data(count: 1024)),
    ])
    defer { server.stop() }
    let port = try await server.start()

    let share = try DirectoryShare(parseFrom: "http://127.0.0.1:\(port)/\(UUID().uuidString).tar")
    var locks: [FileLock] = []

    XCTAssertThrowsError(try share.createConfiguration(retaining: &locks))
    XCTAssertNoThrow(try share.createConfiguration(retaining: &locks))
    XCTAssertEqual(server.requests, 2)

    // The archive itself is still cached
    XCTAssertNoThrow(try share.createConfiguration(retaining: &locks))
    XCTAssertEqual(server.requests, 2)
  }
}

private final class ArchiveServer {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "remote-archive-test")
  private let responses: [(status: String, body: Data)]
  private var served = 0

  var requests: Int { queue.sync { served } }

  init(responses: [(status: String, body: Data)]) throws {
    self.responses = responses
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
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
          let (status, body) = self.responses[min(self.served, self.responses.count - 1)]
          self.served += 1
          let head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
          connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
      }
      listener.start(queue: queue)
    }
  }

  func stop() {
    listener.newConnectionHandler = nil
    listener.cancel()
  }
}
