import XCTest
@testable import tart

import Network
import SwiftDate

final class LeasesTests: XCTestCase {
  func testNoExpired() throws {
    let macAddress = MACAddress(fromString: "11:22:33:44:55:66")!

    let leases = try Leases("""
    {
      name=whatever
      ip_address=66.66.66.66
      hw_address=1,\(macAddress)
      identifier=1,\(macAddress)
      lease=\(Int((Date() - 1.seconds).timeIntervalSince1970).hex)

    }
    {
      name=whatever
      ip_address=1.2.3.4
      hw_address=1,\(macAddress)
      identifier=1,\(macAddress)
      lease=\(Int((Date() + 10.minutes).timeIntervalSince1970).hex)
    }
    {
      name=whatever
      ip_address=66.66.66.66
      hw_address=1,\(macAddress)
      identifier=1,\(macAddress)
      lease=\(Int((Date() - 1.seconds).timeIntervalSince1970).hex)
    }
    """)

    XCTAssertEqual(IPv4Address("1.2.3.4"), leases.ResolveMACAddress(macAddress: macAddress))
  }

  func testDuplicateYetNotExpiredLeases() throws {
    let macAddress = MACAddress(fromString: "11:22:33:44:55:66")!

    let leases = try Leases("""
    {
            name=debian
            ip_address=192.168.64.1
            hw_address=1,\(macAddress)
            identifier=1,\(macAddress)
            lease=\(Int((Date() + 10.minutes).timeIntervalSince1970).hex)
    }
    {
            name=debian
            ip_address=192.168.64.2
            hw_address=1,\(macAddress)
            identifier=1,\(macAddress)
            lease=\(Int((Date() + 5.minutes).timeIntervalSince1970).hex)
    }
    """)

    XCTAssertEqual(IPv4Address("192.168.64.1"), leases.ResolveMACAddress(macAddress: macAddress))
  }

  func testPropertiesWithoutValue() throws {
    let macAddress = MACAddress(fromString: "11:22:33:44:55:66")!
    let otherMACAddress = MACAddress(fromString: "aa:bb:cc:dd:ee:ff")!
    let expiresAt = Int((Date() + 10.minutes).timeIntervalSince1970).hex

    for property in ["name", "name="] {
      let leases = try Leases("""
      {
      \t\(property)
      \tip_address=192.168.64.2
      \thw_address=1,\(otherMACAddress)
      \tidentifier=1,\(otherMACAddress)
      \tlease=\(expiresAt)
      }
      {
      \tname=debian
      \tip_address=192.168.64.3
      \thw_address=1,\(macAddress)
      \tidentifier=1,\(macAddress)
      \tlease=\(expiresAt)
      }
      """)

      XCTAssertEqual(IPv4Address("192.168.64.2"), leases.ResolveMACAddress(macAddress: otherMACAddress))
      XCTAssertEqual(IPv4Address("192.168.64.3"), leases.ResolveMACAddress(macAddress: macAddress))
    }
  }

  func testRequiredPropertiesWithoutValue() throws {
    let macAddress = MACAddress(fromString: "11:22:33:44:55:66")!
    let expiresAt = Int((Date() + 10.minutes).timeIntervalSince1970).hex

    for property in ["ip_address", "hw_address", "lease"] {
      for suffix in ["", "="] {
        let properties = [
          "ip_address": "ip_address=192.168.64.2",
          "hw_address": "hw_address=1,\(macAddress)",
          "lease": "lease=\(expiresAt)",
        ].merging([property: property + suffix]) { $1 }

        let leases = try Leases("{\n" + properties.values.joined(separator: "\n") + "\n}")

        XCTAssertNil(leases.ResolveMACAddress(macAddress: macAddress))
      }
    }
  }

  func testErrorDescriptions() throws {
    XCTAssertThrowsError(try Leases("}")) { error in
      XCTAssertEqual("\(error)", "unexpected DHCPD leases file format on line 1: unexpected lease block end (})")
    }

    XCTAssertThrowsError(try Leases("{\n  name=debian")) { error in
      XCTAssertEqual("\(error)", "truncated DHCPD leases file")
    }
  }
}
