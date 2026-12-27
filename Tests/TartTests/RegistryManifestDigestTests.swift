import Foundation
import Network
import XCTest
@testable import tart

final class RegistryManifestDigestTests: XCTestCase {
  func testPullManifestByDigestRejectsDifferentManifest() async throws {
    let manifestData = try OCIManifest(config: OCIManifestConfig(size: 2, digest: Digest.hash(Data("{}".utf8))), layers: []).toJSON()
    let manifestDigest = Digest.hash(manifestData)
    let otherDigest = Digest.hash(Data("another manifest".utf8))

    let server = try ManifestServer(manifest: manifestData)
    defer { server.stop() }
    let port = try await server.start()
    let registry = try Registry(host: "127.0.0.1:\(port)", namespace: "org/repo", insecure: true, credentialsProviders: [])

    let (_, pulledByDigest) = try await registry.pullManifest(reference: manifestDigest)
    XCTAssertEqual(pulledByDigest, manifestData)

    let (_, pulledByTag) = try await registry.pullManifest(reference: "latest")
    XCTAssertEqual(pulledByTag, manifestData)

    do {
      _ = try await registry.pullManifest(reference: otherDigest)
      XCTFail("a manifest with another digest should be rejected")
    } catch RegistryError.ManifestDigestMismatch(let expected, let actual) {
      XCTAssertEqual(expected, otherDigest)
      XCTAssertEqual(actual, manifestDigest)
    }
  }

  func testCachedRetagPreservesManifestBytes() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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

    let configDigest = Digest.hash(Data("{}".utf8))
    let bytes = Data("""
    {
      "layers": [],
      "schemaVersion": 2,
      "mediaType": "\(ociManifestMediaType)",
      "config": { "size": 2, "mediaType": "\(ociConfigMediaType)", "digest": "\(configDigest)" }
    }
    """.utf8)
    let digest = Digest.hash(bytes)
    XCTAssertNotEqual(Digest.hash(try OCIManifest(fromJSON: bytes).toJSON()), digest)
    let server = try ManifestServer(manifest: bytes)
    defer { server.stop() }
    let port = try await server.start()
    let host = "127.0.0.1:\(port)"
    let registry = try Registry(host: host, namespace: "build/macos", insecure: true, credentialsProviders: [])
    let cached = RemoteName(host: host, namespace: "build/macos", reference: Reference(digest: digest))
    let tags = ["candidate", "release"]
    let result = try await Push().lightweightPushToRegistry(registry: registry, remoteName: cached, references: tags)

    XCTAssertEqual(result.host, host)
    XCTAssertEqual(result.namespace, "build/macos")
    XCTAssertEqual(result.reference.value, digest)
    XCTAssertEqual(server.downloads, ["/v2/build/macos/manifests/\(digest)"])
    let received = server.uploads
    XCTAssertEqual(received.map { $0.path }, tags.map { "/v2/build/macos/manifests/\($0)" })
    XCTAssertEqual(received.map { $0.contentType }, tags.map { _ in ociManifestMediaType })
    XCTAssertEqual(received.map { $0.body }, tags.map { _ in bytes })
    XCTAssertEqual(received.map { Digest.hash($0.body) }, tags.map { _ in result.reference.value })

    let wrongDigest = Digest.hash(Data("different external manifest".utf8))
    let wrong = RemoteName(host: host, namespace: "build/macos", reference: Reference(digest: wrongDigest))
    do {
      _ = try await Push().lightweightPushToRegistry(registry: registry, remoteName: wrong, references: ["rejected"])
      XCTFail("A digest mismatch must stop the retag")
    } catch RegistryError.ManifestDigestMismatch(let expected, let actual) {
      XCTAssertEqual(expected, wrongDigest)
      XCTAssertEqual(actual, digest)
    }
    XCTAssertEqual(server.downloads, ["/v2/build/macos/manifests/\(digest)", "/v2/build/macos/manifests/\(wrongDigest)"])
    XCTAssertEqual(server.uploads.count, tags.count)

    let storage = try VMStorageOCI()
    let record = try storage.create(cached)
    let disk = Data("cached disk fixture".utf8)
    try Data("{}".utf8).write(to: record.configURL)
    try disk.write(to: record.diskURL)
    try Data().write(to: record.nvramURL)
    try bytes.write(to: record.manifestURL)

    let publishedName = "\(host)/build/macos:published"
    let command = try Push.parse(["--insecure", "--populate-cache", cached.description, publishedName])
    try await command.run()

    let published = try RemoteName(publishedName)
    XCTAssertEqual(try storage.digest(published), digest)
    XCTAssertEqual(try Data(contentsOf: storage.open(published).diskURL), disk)
    XCTAssertEqual(server.uploads.last?.path, "/v2/build/macos/manifests/published")
    XCTAssertEqual(server.uploads.last?.body, bytes)
  }

}

/// Serves a fixed manifest and records uploads received by the loopback registry.
private final class ManifestServer {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "registry-manifest-digest-test")
  private let manifest: Data
  private var receivedDownloads: [String] = []
  private var receivedUploads: [(path: String, contentType: String?, body: Data)] = []

  var downloads: [String] { queue.sync { receivedDownloads } }

  var uploads: [(path: String, contentType: String?, body: Data)] {
    queue.sync { receivedUploads }
  }

  init(manifest: Data) throws {
    self.manifest = manifest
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
        self.queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
      }
      listener.start(queue: queue)
      queue.asyncAfter(deadline: .now() + 5) { [listener] in
        guard listener.stateUpdateHandler != nil else { return }
        listener.stateUpdateHandler = nil
        listener.cancel()
        continuation.resume(throwing: NWError.posix(.ETIMEDOUT))
      }
    }
  }

  func stop() { listener.cancel() }

  private func receive(_ connection: NWConnection, buffered: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
      let received = buffered + (data ?? Data())
      guard received.count <= 16384 else {
        connection.cancel()
        return
      }
      guard let headerEnd = received.range(of: Data("\r\n\r\n".utf8)) else {
        if error != nil || complete { connection.cancel() }
        else { self.receive(connection, buffered: received) }
        return
      }
      let lines = String(decoding: received[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      let request = lines.first?.split(separator: " ") ?? []
      guard request.count >= 2 else {
        connection.cancel()
        return
      }

      guard request[0] == "GET" || request[0] == "PUT" else {
        connection.cancel()
        return
      }
      if request[0] == "PUT" {
        let headers = lines.dropFirst().compactMap { line -> (String, String)? in
          let parts = line.split(separator: ":", maxSplits: 1)
          guard parts.count == 2 else { return nil }
          return (parts[0].lowercased(), parts[1].trimmingCharacters(in: .whitespaces))
        }
        guard let length = headers.first(where: { $0.0 == "content-length" }).flatMap({ Int($0.1) }),
              length >= 0, length <= 16384 - headerEnd.upperBound else {
          connection.cancel()
          return
        }
        let bodyEnd = headerEnd.upperBound + length
        guard received.count >= bodyEnd else {
          if error != nil || complete { connection.cancel() }
          else { self.receive(connection, buffered: received) }
          return
        }

        let body = received[headerEnd.upperBound..<bodyEnd]
        let path = String(request[1])
        self.receivedUploads.append((path, headers.first(where: { $0.0 == "content-type" })?.1, body))
        let head = "HTTP/1.1 201 Created\r\nLocation: \(path)\r\nDocker-Content-Digest: \(Digest.hash(body))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
        return
      }

      self.receivedDownloads.append(String(request[1]))
      let head = "HTTP/1.1 200 OK\r\nContent-Type: \(ociManifestMediaType)\r\nContent-Length: \(self.manifest.count)\r\nConnection: close\r\n\r\n"
      connection.send(content: Data(head.utf8) + self.manifest, completion: .contentProcessed { _ in connection.cancel() })
    }
  }
}
