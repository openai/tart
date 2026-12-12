import Foundation
import Network
import XCTest
@testable import tart

final class PushLockTests: XCTestCase {
  func testPushKeepsVMLockedWhileUploading() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    let previousHome = ProcessInfo.processInfo.environment["TART_HOME"]
    setenv("TART_HOME", home.path, 1)
    defer {
      if let previousHome {
        setenv("TART_HOME", previousHome, 1)
      } else {
        unsetenv("TART_HOME")
      }
      try? FileManager.default.removeItem(at: home)
    }

    let vmDir = try VMStorageLocal().create("vm")
    try VMConfig(platform: Linux(), cpuCountMin: 2, memorySizeMin: 512 * 1024 * 1024, diskFormat: .raw).save(toURL: vmDir.configURL)
    XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
    XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data("vm".utf8)))

    // Checks the lock when the first upload request arrives, then fails the push
    let server = try LockProbingServer(lockURL: vmDir.configURL)
    defer { server.stop() }
    let port = try await server.start()
    let registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])

    XCTAssertTrue(try lockableByAnotherProcess(vmDir.configURL))

    // Take the PID lock first, like "tart push" does
    let lock = try vmDir.lock()
    defer { withExtendedLifetime(lock) {} }
    XCTAssertTrue(try lock.trylockShared())
    XCTAssertFalse(try lockableByAnotherProcess(vmDir.configURL))

    do {
      _ = try await vmDir.pushToRegistry(registry: registry, references: ["latest"], chunkSizeMb: 0, concurrency: 1)
      XCTFail("expected the push to fail on the first upload request")
    } catch RegistryError.UnexpectedHTTPStatusCode {
      // The server answers every request with 500
    }

    XCTAssertEqual(server.lockableDuringUpload, false, "\"tart run\" could have started the VM while it was being pushed")
    XCTAssertEqual(server.sharedLockableDuringUpload, true, "a VM that is being pushed should not look running")
  }
}

/// Tries to take the VM's PID lock from another process: exclusively, like "tart run" does,
/// or shared, which only fails when the VM looks running.
private func lockableByAnotherProcess(_ lockURL: URL, shared: Bool = false) throws -> Bool {
  let probe = Process()
  probe.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
  probe.arguments = [
    "-MFcntl=:DEFAULT,:seek", "-e",
    #"open(my $f, "+<", shift) or exit 2; exit(fcntl($f, F_SETLK, pack("qqiss", 0, 0, 0, shift, SEEK_SET)) ? 0 : 1)"#,
    lockURL.path, String(shared ? F_RDLCK : F_WRLCK),
  ]
  try probe.run()
  probe.waitUntilExit()

  switch probe.terminationStatus {
  case 0:
    return true
  case 1:
    return false
  default:
    throw RuntimeError.Generic("lock probe exited with status \(probe.terminationStatus)")
  }
}

/// Answers every request with 500, after recording how the VM could be locked when the first one arrived.
private final class LockProbingServer {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "push-lock-test")
  private let lockURL: URL
  private var lockable: Bool?
  private var sharedLockable: Bool?

  var lockableDuringUpload: Bool? { queue.sync { lockable } }
  var sharedLockableDuringUpload: Bool? { queue.sync { sharedLockable } }

  init(lockURL: URL) throws {
    self.lockURL = lockURL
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
      if self.lockable == nil {
        self.lockable = try? lockableByAnotherProcess(self.lockURL)
        self.sharedLockable = try? lockableByAnotherProcess(self.lockURL, shared: true)
      }
      let response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
  }
}
