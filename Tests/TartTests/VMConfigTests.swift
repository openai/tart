import XCTest
@testable import tart

import Foundation
import Virtualization

final class VMConfigTests: XCTestCase {
  func testVMDisplayConfig() throws {
    // Defaults units (points)
    var vmDisplayConfig = VMDisplayConfig.init(argument: "1234x5678")
    XCTAssertEqual(VMDisplayConfig(width: 1234, height: 5678, unit: nil), vmDisplayConfig)

    // Explicit units (points)
    vmDisplayConfig = VMDisplayConfig.init(argument: "1234x5678pt")
    XCTAssertEqual(VMDisplayConfig(width: 1234, height: 5678, unit: .point), vmDisplayConfig)

    // Explicit units (pixels)
    vmDisplayConfig = VMDisplayConfig.init(argument: "1234x5678px")
    XCTAssertEqual(VMDisplayConfig(width: 1234, height: 5678, unit: .pixel), vmDisplayConfig)

    // Explicit units (pixels) and pixel density
    vmDisplayConfig = VMDisplayConfig.init(argument: "2880x1800px@144")
    XCTAssertEqual(VMDisplayConfig(width: 2880, height: 1800, unit: .pixel, pixelsPerInch: 144), vmDisplayConfig)
    XCTAssertEqual(vmDisplayConfig?.description, "2880x1800px@144")

    // Invalid pixel density
    for argument in ["2880x1800px@", "2880x1800px@0", "2880x1800px@abc", "2880x1800px@@144", "oopsx1800px@144", "2880x1800x999px@144"] {
      XCTAssertNil(VMDisplayConfig(argument: argument), argument)
    }
  }

  func testSSHUserSerialization() throws {
    var config = VMConfig(platform: Linux(), cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024)
    XCTAssertNil(config.sshUser)

    config.sshUser = "admin"
    let decoded = try VMConfig(fromJSON: try config.toJSON())
    XCTAssertEqual(decoded.sshUser, "admin")

    var JSONObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try config.toJSON()) as? [String: Any])
    JSONObject.removeValue(forKey: "sshUser")
    let legacyConfig = try VMConfig(fromJSON: try JSONSerialization.data(withJSONObject: JSONObject))
    XCTAssertNil(legacyConfig.sshUser)
  }

  func testLinuxMachineIdentifierSerialization() throws {
    let originalIdentifier = VZGenericMachineIdentifier()
    let originalConfig = VMConfig(
      platform: Linux(machineIdentifier: originalIdentifier), cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024
    )
    let encodedConfigData = try originalConfig.toJSON()

    let decodedConfig = try VMConfig(fromJSON: encodedConfigData)
    let decodedLinux = try XCTUnwrap(decodedConfig.platform as? Linux)
    let decodedMachineIdentifier = try XCTUnwrap(decodedLinux.machineIdentifier)

    XCTAssertEqual(
      decodedMachineIdentifier.dataRepresentation,
      originalIdentifier.dataRepresentation,
      "decoded machine identifier should match original identifier"
    )

    let platformConfiguration = try decodedLinux.platform(
      nvramURL: URL(fileURLWithPath: "/dev/null"),
      needsNestedVirtualization: false
    )
    let decodedPlatformConfiguration = try XCTUnwrap(
      platformConfiguration as? VZGenericPlatformConfiguration
    )

    XCTAssertEqual(
      decodedPlatformConfiguration.machineIdentifier.dataRepresentation,
      originalIdentifier.dataRepresentation,
      "platform configuration should reuse decoded machine identifier"
    )
  }

  func testLegacyLinuxConfigWithoutMachineIdentifier() throws {
    let originalIdentifier = VZGenericMachineIdentifier()
    let originalConfig = VMConfig(
      platform: Linux(machineIdentifier: originalIdentifier), cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024
    )
    let encodedConfigData = try originalConfig.toJSON()

    var configJSONObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedConfigData) as? [String: Any])
    configJSONObject.removeValue(forKey: "machineIdentifier")
    let legacyConfigData = try JSONSerialization.data(withJSONObject: configJSONObject)

    let decodedConfig = try VMConfig(fromJSON: legacyConfigData)
    let decodedLinux = try XCTUnwrap(decodedConfig.platform as? Linux)

    XCTAssertNil(decodedLinux.machineIdentifier, "missing machineIdentifier should be decoded as nil")
  }

  func testInvalidMACAddressIsReportedUnderMACAddressKey() throws {
    let config = VMConfig(platform: Linux(), cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024)
    var configJSONObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try config.toJSON()) as? [String: Any])
    configJSONObject["macAddress"] = "not-a-mac-address"
    let configData = try JSONSerialization.data(withJSONObject: configJSONObject)

    XCTAssertThrowsError(try VMConfig(fromJSON: configData)) { error in
      guard case DecodingError.dataCorrupted(let context) = error else {
        return XCTFail("unexpected error: \(error)")
      }
      XCTAssertEqual(context.codingPath.last?.stringValue, "macAddress")
    }
  }

  #if arch(arm64)
    func testUnsupportedHardwareModelError() throws {
      let config = VMConfig(platform: Linux(), cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024)
      var configJSONObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try config.toJSON()) as? [String: Any])
      configJSONObject["os"] = "darwin"
      configJSONObject["ecid"] = VZMacMachineIdentifier().dataRepresentation.base64EncodedString()
      configJSONObject["hardwareModel"] = Data([0]).base64EncodedString()
      let configData = try JSONSerialization.data(withJSONObject: configJSONObject)

      XCTAssertThrowsError(try VMConfig(fromJSON: configData)) { error in
        XCTAssertEqual("\(error)", "host macOS version is outdated to run this virtual machine")
      }
    }
  #endif
}
