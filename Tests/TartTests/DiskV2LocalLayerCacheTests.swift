import XCTest
@testable import tart

// Pulls whose layers all come from the local layer cache never contact the registry,
// so these tests don't need the registry that LayerizerTests runs in Docker.
final class DiskV2LocalLayerCacheTests: XCTestCase {
  private typealias Layer = (digest: String, contents: Data)

  private let chunk = 4 * 1024 * 1024

  func testPullFromLocalLayerCache() async throws {
    try await pullFromLocalLayerCache(deduplicate: false)
  }

  func testPullFromLocalLayerCacheWithDeduplication() async throws {
    try await pullFromLocalLayerCache(deduplicate: true)
  }

  private func pullFromLocalLayerCache(deduplicate: Bool) async throws {
    // Layers that aren't a multiple of the 4 MiB chunk size, mixing random data and zero chunks
    let layers = [
      layer("a", randomData(chunk) + Data(count: chunk) + randomData(chunk + 12345)),
      layer("b", Data(count: 2 * chunk)),
      layer("c", randomData(5 * 1024 * 1024 + 7)),
    ]

    // Two of the layers are at different offsets than in the cached image
    let (diskURL, expected) = try await pull([layers[1], layers[0], layers[2]], cached: layers, deduplicate: deduplicate)

    XCTAssertEqual(try Data(contentsOf: diskURL), expected)
  }

  func testPullFromLocalLayerCacheKeepsHoles() async throws {
    // Mostly zeros, because APFS allocates a sparse file in full once it is more than about half data
    let layers = [
      layer("a", randomData(chunk) + Data(count: 4 * chunk) + randomData(12345)),
      layer("b", Data(count: 8 * chunk)),
      layer("c", randomData(5 * 1024 * 1024 + 7)),
    ]

    let (diskURL, expected) = try await pull([layers[2], layers[0], layers[1]], cached: layers, deduplicate: false)

    XCTAssertEqual(try Data(contentsOf: diskURL), expected)
    // 48 MiB of the 57 MiB are zero chunks, which are left as holes rather than written
    XCTAssertLessThanOrEqual(try allocatedBytes(diskURL), expected.count - 6 * chunk)
  }

  /// Pulls an image made of `pulled`, with a local layer cache holding an image made of `cached`,
  /// and returns the pulled disk and the contents it should have.
  private func pull(_ pulled: [Layer], cached: [Layer], deduplicate: Bool) async throws -> (URL, Data) {
    let cachedDiskURL = temporaryURL()
    try cached.map(\.contents).reduce(Data(), +).write(to: cachedDiskURL)
    let cache = try XCTUnwrap(try LocalLayerCache("cached", 0, cachedDiskURL, OCIManifest(
      config: OCIManifestConfig(size: 0, digest: "sha256:" + String(repeating: "0", count: 64)),
      layers: cached.map(manifestLayer)
    )))

    let diskURL = temporaryURL()
    let registry = try Registry(baseURL: URL(string: "http://127.0.0.1:1/v2/")!, namespace: "unused")

    try await DiskV2.pull(registry: registry, diskLayers: pulled.map(manifestLayer), diskURL: diskURL,
                          concurrency: 2, progress: Progress(), localLayerCache: cache, deduplicate: deduplicate)

    return (diskURL, pulled.map(\.contents).reduce(Data(), +))
  }

  private func allocatedBytes(_ url: URL) throws -> Int {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let fd = handle.fileDescriptor
    let size = lseek(fd, 0, SEEK_END)
    var offset: off_t = 0
    var total = 0

    while offset < size {
      let dataStart = lseek(fd, offset, SEEK_DATA)
      if dataStart < 0 {
        break
      }
      let holeStart = lseek(fd, dataStart, SEEK_HOLE)
      total += Int(holeStart - dataStart)
      offset = holeStart
    }

    return total
  }

  private func layer(_ digestCharacter: Character, _ contents: Data) -> Layer {
    ("sha256:" + String(repeating: digestCharacter, count: 64), contents)
  }

  private func manifestLayer(_ layer: Layer) -> OCIManifestLayer {
    OCIManifestLayer(mediaType: diskV2MediaType, size: layer.contents.count, digest: layer.digest,
                     uncompressedSize: UInt64(layer.contents.count),
                     uncompressedContentDigest: Digest.hash(layer.contents))
  }

  private func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
    return data
  }

  private func temporaryURL() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: url)
    }
    return url
  }
}
