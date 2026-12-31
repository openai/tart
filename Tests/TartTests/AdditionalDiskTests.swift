import Virtualization
import XCTest
@testable import tart

final class AdditionalDiskTests: XCTestCase {
  func testIPv6NBDURL() throws {
    guard #available(macOS 14, *) else {
      throw XCTSkip("Network Block Devices require macOS 14 or newer")
    }

    for url in ["nbd://[::1]:10809/export", "nbd://[2001:db8::1]/export"] {
      for (options, readOnly) in [("", false), (":ro", true), (":ro,sync=none", true)] {
        let disk = try AdditionalDisk(parseFrom: url + options)
        let attachment = try XCTUnwrap(disk.configuration.attachment as? VZNetworkBlockDeviceStorageDeviceAttachment)

        XCTAssertEqual(attachment.url, URL(string: url))
        XCTAssertEqual(attachment.isForcedReadOnly, readOnly)
      }
    }
  }

  func testExtraColonsAroundPathAreIgnored() {
    for parseFrom in ["disk.img:ro", "disk.img::ro", "disk.img:ro:", ":disk.img:ro"] {
      let (path, readOnly, _, _) = AdditionalDisk.parseOptions(parseFrom)

      XCTAssertEqual(path, "disk.img", parseFrom)
      XCTAssertTrue(readOnly, parseFrom)
    }
  }
}
