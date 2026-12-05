import Foundation
import XAttr

private let asifDiskSizeCacheAttribute = "run.tart.asif-disk-size"

private struct ASIFDiskSizeCache: Codable {
  let modificationTimeNanoseconds: UInt64
  let sizeBytes: UInt64
}

extension URL {
  func asifDiskModificationTimeNanoseconds() -> UInt64? {
    guard let values = try? resourceValues(forKeys: [.contentModificationDateKey]),
          let modificationDate = values.contentModificationDate else {
      return nil
    }

    let nanoseconds = modificationDate.timeIntervalSince1970 * 1_000_000_000
    guard nanoseconds.isFinite, nanoseconds >= 0, nanoseconds <= Double(UInt64.max) else {
      return nil
    }

    return UInt64(nanoseconds.rounded())
  }

  func cachedASIFDiskSizeBytes(forModificationTime modificationTimeNanoseconds: UInt64) -> Int? {
    guard let data = try? extendedAttributeValue(forName: asifDiskSizeCacheAttribute),
          let cache = try? JSONDecoder().decode(ASIFDiskSizeCache.self, from: data),
          cache.modificationTimeNanoseconds == modificationTimeNanoseconds,
          let sizeBytes = Int(exactly: cache.sizeBytes) else {
      return nil
    }

    return sizeBytes
  }

  func cacheASIFDiskSizeBytes(
    _ sizeBytes: Int,
    ifModificationTimeIs expectedModificationTimeNanoseconds: UInt64
  ) {
    guard sizeBytes >= 0,
          asifDiskModificationTimeNanoseconds() == expectedModificationTimeNanoseconds,
          let data = try? JSONEncoder().encode(ASIFDiskSizeCache(
            modificationTimeNanoseconds: expectedModificationTimeNanoseconds,
            sizeBytes: UInt64(sizeBytes)
          )) else {
      return
    }

    try? setExtendedAttribute(name: asifDiskSizeCacheAttribute, value: data)
  }
}
