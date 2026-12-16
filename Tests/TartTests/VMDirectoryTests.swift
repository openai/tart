import Foundation
import Virtualization
import XCTest
@testable import tart

final class VMDirectoryTests: XCTestCase {

  func testRegenerateLinuxMachineIdentifierReplacesIdentifierAndDeletesState() throws {
    let vmDir = try temporaryVMDirectory()
    let originalIdentifier = VZGenericMachineIdentifier()
    let originalConfig = try writeLinuxConfig(machineIdentifier: originalIdentifier, to: vmDir)
    try touch(vmDir.stateURL)

    try vmDir.regenerateLinuxMachineIdentifier()

    let config = try VMConfig(fromURL: vmDir.configURL)
    let linux = try XCTUnwrap(config.platform as? Linux)
    let newIdentifier = try XCTUnwrap(linux.machineIdentifier)
    XCTAssertNotEqual(newIdentifier.dataRepresentation, originalIdentifier.dataRepresentation)
    XCTAssertFalse(FileManager.default.fileExists(atPath: vmDir.stateURL.path))
    XCTAssertEqual(config.macAddress.string, originalConfig.macAddress.string)
  }

  func testRegenerateLinuxMachineIdentifierAssignsMissingIdentifier() throws {
    let vmDir = try temporaryVMDirectory()
    try writeLinuxConfig(machineIdentifier: nil, to: vmDir)

    try vmDir.regenerateLinuxMachineIdentifier()

    let linux = try XCTUnwrap(VMConfig(fromURL: vmDir.configURL).platform as? Linux)
    XCTAssertNotNil(linux.machineIdentifier)
  }

  func testWriteVNCURLCreatesOwnerReadableOnlyDocument() throws {
    let vmDir = try temporaryVMDirectory()
    let vncURL = URL(string: "vnc://:abandon-ability-able-about@127.0.0.1:55352")!

    let oldUmask = umask(0o022)
    defer { umask(oldUmask) }

    try vmDir.writeVNCURL(vncURL)

    // The connection string embeds a generated passphrase, so the document
    // must end up owner-only regardless of the umask
    let attributes = try FileManager.default.attributesOfItem(atPath: vmDir.vnclocFile.path)
    XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, NSNumber(value: 0o600))

    let propertyList = try PropertyListSerialization.propertyList(from: Data(contentsOf: vmDir.vnclocFile), format: nil)
    XCTAssertEqual((propertyList as? [String: Any])?["URL"] as? String, vncURL.absoluteString)

    XCTAssertFalse(FileManager.default.fileExists(atPath: vmDir.vnclocFile.appendingPathExtension("tmp").path))
  }

  func testWriteVNCURLReplacesExistingDocument() throws {
    let vmDir = try temporaryVMDirectory()

    try vmDir.writeVNCURL(URL(string: "vnc://192.168.64.2")!)
    try vmDir.writeVNCURL(URL(string: "vnc://192.168.64.3")!)

    let propertyList = try PropertyListSerialization.propertyList(from: Data(contentsOf: vmDir.vnclocFile), format: nil)
    XCTAssertEqual((propertyList as? [String: Any])?["URL"] as? String, "vnc://192.168.64.3")
  }

  func testWriteVNCURLStampsWriterAsOwner() throws {
    let vmDir = try temporaryVMDirectory()

    try vmDir.writeVNCURL(URL(string: "vnc://192.168.64.2")!)

    // The document must carry the writing process's identity so that
    // "tart vnc-url" can match it against the VM's PID lock holder
    let connection = try vmDir.readVNCConnection()
    XCTAssertEqual(connection.url, "vnc://192.168.64.2")
    XCTAssertEqual(connection.owner, ProcessIdentity.currentProcess())
  }

  func testReadVNCConnectionRejectsDocumentWithoutOwner() throws {
    let vmDir = try temporaryVMDirectory()

    // Connection documents without the stamping run's owner are treated as
    // corrupted: "tart run" always writes it
    let ownerlessDocument = try PropertyListSerialization.data(
      fromPropertyList: ["URL": "vnc://192.168.64.2"],
      format: .xml,
      options: 0
    )
    try ownerlessDocument.write(to: vmDir.vnclocFile)

    XCTAssertThrowsError(try vmDir.readVNCConnection())
  }

  func testExportToArchiveExcludesVNCConnectionFiles() throws {
    let vmDir = try temporaryVMDirectory()
    try touch(vmDir.configURL)
    try touch(vmDir.diskURL)
    try touch(vmDir.nvramURL)
    try vmDir.writeVNCURL(URL(string: "vnc://:abandon-ability-able-about@127.0.0.1:55352")!)
    try touch(vmDir.vnclocTemporaryFile)

    let archiveURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tar")
    addTeardownBlock { try? FileManager.default.removeItem(at: archiveURL) }

    try vmDir.exportToArchive(path: archiveURL.path)

    // Exporting must not remove the live connection document
    XCTAssertTrue(FileManager.default.fileExists(atPath: vmDir.vnclocFile.path))

    let importedDir = try temporaryVMDirectory()
    try importedDir.importFromArchive(path: archiveURL.path)

    XCTAssertTrue(FileManager.default.fileExists(atPath: importedDir.configURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: importedDir.diskURL.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: importedDir.vnclocFile.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: importedDir.vnclocTemporaryFile.path))
  }

  @discardableResult
  private func writeLinuxConfig(machineIdentifier: VZGenericMachineIdentifier?, to vmDir: VMDirectory) throws -> VMConfig {
    var linux = Linux()
    linux.machineIdentifier = machineIdentifier
    let config = VMConfig(platform: linux, cpuCountMin: 2, memorySizeMin: 1024 * 1024 * 1024)
    try config.save(toURL: vmDir.configURL)
    return config
  }

  private func temporaryVMDirectory() throws -> VMDirectory {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: url)
    }

    return VMDirectory(baseURL: url)
  }

  private func touch(_ url: URL) throws {
    XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
  }
}
