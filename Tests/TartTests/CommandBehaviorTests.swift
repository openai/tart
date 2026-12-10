import Foundation
import ArgumentParser
import Virtualization
import XCTest
@testable import tart

final class CommandBehaviorTests: XCTestCase {
  func testListSurvivesUnavailableDiskCapacity() async throws {
    try await withTemporaryTartHome {
      let previousPath = try installUnavailableDiskutil()
      defer { restoreEnvironment("PATH", to: previousPath) }

      let local = try VMStorageLocal()
      let oci = try VMStorageOCI()
      for (name, diskFormat) in [("unavailable", DiskImageFormat.asif), ("healthy", .raw)] {
        let remoteName = try RemoteName("example.com/org/\(name):latest")
        for vmDir in [try local.create(name), try oci.create(remoteName)] {
          var vmConfig = config()
          vmConfig.diskFormat = diskFormat
          try vmConfig.save(toURL: vmDir.configURL)
          XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
          // The diskutil stub simulates a locked ASIF disk without needing a running VM.
          XCTAssertTrue(FileManager.default.createFile(
            atPath: vmDir.diskURL.path,
            contents: Data(repeating: 0, count: 4096)
          ))
          if diskFormat == .asif {
            XCTAssertThrowsError(try vmDir.diskSizeBytes())
          }
        }
      }

      for sourceArguments in [[], ["--source", "local"], ["--source", "oci"]] {
        let json = try await commandOutput(List.self, sourceArguments + ["--format", "json"])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.count, sourceArguments.isEmpty ? 4 : 2)
        for row in rows {
          let name = try XCTUnwrap(row["Name"] as? String)
          if name.contains("unavailable") {
            XCTAssertTrue(row["Disk"] is NSNull)
          } else {
            XCTAssertEqual(row["Disk"] as? Int, 0)
          }
          XCTAssertEqual(row["State"] as? String, "stopped")
          XCTAssertEqual(row["Running"] as? Bool, false)
        }

        let text = try await commandOutput(List.self, sourceArguments)
        XCTAssertTrue(text.contains("unavailable"))
        XCTAssertTrue(text.contains("healthy"))
        XCTAssertTrue(text.contains("-"))

        let quiet = try await commandOutput(List.self, sourceArguments + ["--quiet"])
        XCTAssertEqual(quiet.split(separator: "\n").map(String.init), rows.compactMap { $0["Name"] as? String })
      }
    }
  }

  func testQuietListDoesNotProbeDisks() async throws {
    try await withTemporaryTartHome {
      let markerURL = try temporaryDirectory().appendingPathComponent("diskutil-called")
      let previousPath = try installUnavailableDiskutil(beforeFailure: "/usr/bin/touch \"\(markerURL.path)\"")
      defer { restoreEnvironment("PATH", to: previousPath) }

      let digest = "sha256:" + String(repeating: "a", count: 64)
      for name in ["b-asif", "a-asif"] {
        let remoteName = try RemoteName("example.com/org/\(name)@\(digest)")
        for vmDir in [try VMStorageLocal().create(name), try VMStorageOCI().create(remoteName)] {
          var vmConfig = config()
          vmConfig.diskFormat = .asif
          try vmConfig.save(toURL: vmDir.configURL)
          XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
          XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))
        }
      }

      let localNames = ["a-asif", "b-asif"]
      let ociNames = ["example.com/org/a-asif@\(digest)", "example.com/org/b-asif@\(digest)"]
      let cases: [([String], [String])] = [
        ([], localNames + ociNames),
        (["--source", "local"], localNames),
        (["--source", "oci"], ociNames),
      ]
      for (sourceArguments, expectedNames) in cases {
        let output = try await commandOutput(List.self, sourceArguments + ["--quiet"])
        XCTAssertEqual(output.split(separator: "\n").map(String.init), expectedNames)
      }

      XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }
  }

  func testListSkipsLocalVMsDeletedDuringMetadataLookup() async throws {
    try await assertListSurvivesDeletion(sourceArguments: ["--source", "local"])
  }

  func testListSkipsOCIVMsDeletedDuringMetadataLookup() async throws {
    try await assertListSurvivesDeletion(sourceArguments: ["--source", "oci"])
  }

  func testListSkipsVMsDeletedDuringMetadataLookupAcrossSources() async throws {
    try await assertListSurvivesDeletion(sourceArguments: [])
  }

  func testListPreservesMetadataPermissionErrors() async throws {
    for source in ["local", "oci"] {
      try await withTemporaryTartHome {
        let vmDir = try source == "local" ? VMStorageLocal().create("inaccessible") :
          VMStorageOCI().create(RemoteName("example.com/org/inaccessible:latest"))
        var vmConfig = config()
        vmConfig.diskFormat = .asif
        try vmConfig.save(toURL: vmDir.configURL)
        XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
        XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))
        defer {
          try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vmDir.baseURL.path)
        }

        let previousPath = try installUnavailableDiskutil(beforeFailure: "/bin/chmod 000 \"${4%/*}\"")
        defer { restoreEnvironment("PATH", to: previousPath) }
        do {
          _ = try await commandOutput(List.self, ["--source", source, "--format", "json"])
          XCTFail("list should report metadata permission errors")
        } catch {
          XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
          XCTAssertEqual((error as NSError).code, NSFileReadNoPermissionError)
        }
      }
    }
  }

  func testASIFResizeFailureIsReportedOnce() throws {
    try withTemporaryTartHome {
      let previousPath = try installUnavailableDiskutil(beforeFailure: """
      if [ "$2" = info ]; then
        echo '<plist version="1.0"><dict><key>Size</key><integer>1000000000</integer></dict></plist>'
        exit 0
      fi
      """)
      defer { restoreEnvironment("PATH", to: previousPath) }

      let vmDir = try makeStandaloneVM(named: "asif", diskContents: "disk")
      var vmConfig = try VMConfig(fromURL: vmDir.configURL)
      vmConfig.diskFormat = .asif
      try vmConfig.save(toURL: vmDir.configURL)

      XCTAssertThrowsError(try vmDir.resizeDisk(2)) { error in
        XCTAssertEqual("\(error)", "Failed to resize ASIF disk image: Resource temporarily unavailable\n")
      }
    }
  }

  func testGetSurvivesUnavailableDiskCapacity() async throws {
    try await withTemporaryTartHome {
      let previousPath = try installUnavailableDiskutil()
      defer { restoreEnvironment("PATH", to: previousPath) }

      let vmDir = try VMStorageLocal().create("unavailable")
      var vmConfig = config()
      vmConfig.diskFormat = .asif
      try vmConfig.save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(
        atPath: vmDir.diskURL.path,
        contents: Data(repeating: 0, count: 4096)
      ))
      XCTAssertThrowsError(try vmDir.diskSizeBytes())

      let json = try await commandOutput(Get.self, ["unavailable", "--format", "json"])
      let info = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
      XCTAssertTrue(info["Disk"] is NSNull)
      XCTAssertEqual(info["DiskFormat"] as? String, "asif")
      XCTAssertEqual(info["State"] as? String, "stopped")

      let text = try await commandOutput(Get.self, ["unavailable"])
      XCTAssertTrue(text.contains("asif"))
      XCTAssertTrue(text.contains("-"))
    }
  }

  func testRunRejectsSerialWithSerialPath() {
    XCTAssertThrowsError(try Run.parse(["vm", "--serial", "--serial-path", "/dev/null"])) { error in
      XCTAssertEqual(Run.message(for: error), "--serial and --serial-path are mutually exclusive")
    }
  }

  func testNoUSBAccessoriesDoesNotEnableSuspendable() throws {
    try withTemporaryTartHome {
      let vmDir = try VMStorageLocal().create("no-usb-accessories")
      try config().save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))

      let command = try Run.parseAsRoot(["no-usb-accessories", "--no-usb-accessories"]) as! Run

      XCTAssertTrue(command.noUSBAccessories)
      XCTAssertFalse(command.suspendable)
      XCTAssertFalse(command.noAudio)
      XCTAssertFalse(command.noGraphics)
    }
  }

  func testUSBRequiresASupportedAndEntitledBuild() throws {
    try withTemporaryTartHome {
      _ = try makeStandaloneVM(named: "usb", diskContents: "")

      // The test runner never has the entitlement, whichever macOS it runs on
      XCTAssertThrowsError(try Run.parseAsRoot(["usb", "--usb=any"])) { error in
        XCTAssertTrue(Run.message(for: error).contains("--usb requires macOS 27"), Run.message(for: error))
      }
    }
  }

  @available(macOS 14, *)
  func testUSBAttachDetachesTheOtherVMsWithARelativeTartHome() async throws {
    try await withTemporaryTartHome {
      let target = try makeStandaloneVM(named: "target", diskContents: "")
      let other = try makeStandaloneVM(named: "other", diskContents: "")
      let home = try Config().tartHomeDir
      let workingDirectory = FileManager.default.currentDirectoryPath
      var requests: [String] = []

      defer { FileManager.default.changeCurrentDirectoryPath(workingDirectory) }

      let sockets = [
        try await USBSocket(target.usbSocketURL) {
          requests.append("target \($0)")
          return USBReply(devices: [USBDeviceInfo(Device: "1050:0402", Name: "YubiKey", Attached: false)])
        },
        try await USBSocket(other.usbSocketURL) {
          requests.append("other \($0)")
          return USBReply(devices: [])
        },
      ]
      let servers = sockets.map { socket in Task { try await socket.run() } }

      defer { servers.forEach { $0.cancel() } }

      setenv("TART_HOME", home.lastPathComponent, 1)

      // These all open the target VM, so none of them may detach the device from it
      var names = ["target", "./target"]

      if FileManager.default.fileExists(atPath: home.appendingPathComponent("vms/TARGET").path) {
        names.append("TARGET")
      }

      for name in names {
        requests = []
        FileManager.default.changeCurrentDirectoryPath(home.deletingLastPathComponent().path)

        try await USBAttach.parse([name, "1050:0402"]).run()

        XCTAssertEqual(requests, ["target list", "other detach 1050:0402", "target attach 1050:0402"], name)
      }
    }
  }

  #if arch(arm64)
    func testUSBCannotBeUsedWithSuspendable() throws {
      try withTemporaryTartHome {
        _ = try makeStandaloneVM(named: "usb-suspendable", diskContents: "")

        XCTAssertThrowsError(try Run.parseAsRoot(["usb-suspendable", "--usb=any", "--suspendable"])) { error in
          XCTAssertTrue(Run.message(for: error).contains("--usb cannot be used with --suspendable"), Run.message(for: error))
        }
      }
    }

    func testVMWithAWindowGetsUSBWithoutTheOption() throws {
      try withTemporaryTartHome {
        let vmDir = try makeStandaloneVM(named: "usb-menu", diskContents: "")

        func usbPassthrough(_ arguments: String..., supported: Bool = true) throws -> Bool {
          try (Run.parseAsRoot(["usb-menu"] + arguments) as! Run).usbPassthrough(supported: supported)
        }

        XCTAssertTrue(try usbPassthrough())
        XCTAssertTrue(try usbPassthrough("--vnc", "--graphics"))
        XCTAssertFalse(try usbPassthrough(supported: false))
        XCTAssertFalse(try usbPassthrough("--no-graphics"))
        XCTAssertFalse(try usbPassthrough("--vnc"))
        XCTAssertFalse(try usbPassthrough("--suspendable"))

        XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.stateURL.path, contents: Data()))
        XCTAssertFalse(try usbPassthrough())
      }
    }
  #endif

  func testPushRejectsInvalidConcurrencyAndChunkSize() {
    XCTAssertThrowsError(try Push.parse(["vm", "example.com/org/vm:latest", "--concurrency", "0"]))
    XCTAssertThrowsError(try Push.parse(["vm", "example.com/org/vm:latest", "--chunk-size=-1"]))
    XCTAssertNoThrow(try Push.parse(["vm", "example.com/org/vm:latest", "--chunk-size", "0"]))
  }

  func testResolveIPWithoutWaitReturnsAfterOneAttempt() async throws {
    let startedAt = Date()
    let ip = try await IP.resolveIP(MACAddress(fromString: "00:00:00:00:00:00")!, resolutionStrategy: .dhcp)

    XCTAssertNil(ip)
    XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1)
  }

  func testLoginRejectsImproperlyFormattedHostWithoutValidation() {
    XCTAssertThrowsError(try Login.parse(["--no-validate", "https://ghcr.io"]))
    XCTAssertNoThrow(try Login.parse(["--no-validate", "ghcr.io"]))
  }

  func testCreateRejectsRemoteName() {
    XCTAssertThrowsError(try Create.parse(["org/vm", "--linux"]))
    XCTAssertNoThrow(try Create.parse(["vm", "--linux"]))
  }

  func testSetRejectsInvalidArguments() {
    XCTAssertThrowsError(try Set.parse(["org/vm", "--cpu", "4"]))
    XCTAssertThrowsError(try Set.parse(["vm", "--cpu", "0"]))
    XCTAssertThrowsError(try Set.parse(["vm", "--memory", "0"]))
    XCTAssertThrowsError(try Set.parse(["vm", "--disk-size", "0"]))
    XCTAssertThrowsError(try Set.parse(["vm", "--random-mac", "--mac", "00:11:22:33:44:55"]))
    XCTAssertNoThrow(try Set.parse(["vm", "--cpu", "4"]))
  }

  func testValidateLocalName() {
    XCTAssertThrowsError(try validateLocalName("org/vm"))
    XCTAssertThrowsError(try validateLocalName("ghcr.io/org/vm", argument: "<new-name>"))
    XCTAssertNoThrow(try validateLocalName("vm"))
  }

  func testValidateGreaterThanZero() {
    XCTAssertThrowsError(try validateGreaterThanZero(0 as UInt16?, option: "cpu"))
    XCTAssertNoThrow(try validateGreaterThanZero(4 as UInt16?, option: "cpu"))
    XCTAssertNoThrow(try validateGreaterThanZero(nil as UInt16?, option: "cpu"))
  }

  func testVsockSocketPortsParseAndValidate() throws {
    try withTemporaryTartHome {
      let vmDir = try VMStorageLocal().create("vsock")
      try config().save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))

      let command = try Run.parseAsRoot([
        "vsock", "--net-softnet-block=10.0.0.0/8", "--vsock-socket", "4000", "--vsock-socket=4001",
      ]) as! Run
      XCTAssertEqual(command.vsockSocket, [4000, 4001])
      XCTAssertTrue(command.netSoftnet)
      XCTAssertEqual(vmDir.vsockSocketURL(port: 4000).lastPathComponent, "vsock-4000.sock")
      XCTAssertEqual(vmDir.vsockSocketURL(port: 4000).deletingLastPathComponent().standardizedFileURL,
                     vmDir.baseURL.standardizedFileURL)

      for invalid in [["0"], ["8080"], ["4000", "4000"]] {
        XCTAssertThrowsError(try Run.parseAsRoot(["vsock"] + invalid.flatMap { ["--vsock-socket", $0] }),
                             "\(invalid) should be refused")
      }
    }
  }

  func testStandaloneDeleteDoesNotInitializeContentStore() throws {
    try withTemporaryTartHome {
      let vmDir = try VMStorageLocal().create("standalone")
      try config().save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))

      let contentStoreURL = try Config().tartCacheDir.appendingPathComponent("content", isDirectory: true)
      XCTAssertFalse(FileManager.default.fileExists(atPath: contentStoreURL.path))

      try vmDir.delete()

      XCTAssertFalse(FileManager.default.fileExists(atPath: vmDir.baseURL.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: contentStoreURL.path))
    }
  }

  func testFileNotFoundRequiresCocoaErrorDomain() {
    XCTAssertTrue(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError).isFileNotFound())
    XCTAssertTrue(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError).isFileNotFound())
    XCTAssertFalse(RuntimeError.VMIsRunning("running").isFileNotFound())
  }

  func testExportDerivesDefaultPathFromRemoteName() async throws {
    try await withTemporaryTartHome {
      let vmDir = try VMStorageOCI().create(try RemoteName("example.com/org/vm:latest"))
      try config().save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))

      let workingDirectory = try temporaryDirectory()
      let previousDirectory = FileManager.default.currentDirectoryPath
      FileManager.default.changeCurrentDirectoryPath(workingDirectory.path)
      defer { FileManager.default.changeCurrentDirectoryPath(previousDirectory) }

      try await Export.parse(["example.com/org/vm:latest"]).run()

      XCTAssertTrue(FileManager.default.fileExists(atPath: workingDirectory.appendingPathComponent("vm:latest.tvm").path))
    }
  }

  func testFQNReportsMissingRemoteImage() async throws {
    try await withTemporaryTartHome {
      do {
        try await FQN.parse(["example.com/org/vm:latest"]).run()
        XCTFail("expected a remote image that isn't cached to be reported as missing")
      } catch let error as RuntimeError {
        XCTAssertEqual(error.description, "the specified VM \"example.com/org/vm:latest\" does not exist")
      }
    }
  }

  func testClonePruneLimitFromEnvironment() throws {
    let key = "TART_CLONE_PRUNE_LIMIT"
    let previous = ProcessInfo.processInfo.environment[key]
    defer { restoreEnvironment(key, to: previous) }

    let args = ["source", "destination"]
    unsetenv(key)
    XCTAssertEqual(try Clone.parse(args).pruneLimitBytes(), 100 << 30)
    setenv(key, "20", 1)
    XCTAssertEqual(try Clone.parse(args).pruneLimitBytes(), 20 << 30)

    for invalid in ["invalid", String(UInt.max)] {
      setenv(key, invalid, 1)
      XCTAssertThrowsError(try Clone.parse(args).pruneLimitBytes())
      XCTAssertEqual(try Clone.parse(args + ["--prune-limit", "0"]).pruneLimitBytes(), 0)
    }
  }

  func testPruneRejectsUnsupportedEntries() {
    XCTAssertThrowsError(try Prune.parse(["--entries", "vm", "--older-than", "7"]))
    XCTAssertNoThrow(try Prune.parse(["--entries", "vms", "--older-than", "7"]))
  }

  func testPruneRejectsOutOfRangeOlderThanAndSpaceBudget() {
    let maxOlderThan = UInt(Int.max) - 1
    XCTAssertNoThrow(try Prune.parseAsRoot(["--older-than", String(maxOlderThan)]))
    for olderThan in [maxOlderThan + 1, UInt.max] {
      XCTAssertThrowsError(try Prune.parseAsRoot(["--older-than", String(olderThan)]), "--older-than \(olderThan)") { error in
        XCTAssertEqual(Prune.message(for: error), "--older-than cannot be more than 9223372036854775806 days")
      }
    }

    let maxSpaceBudget = UInt.max >> 30
    for option in ["--space-budget", "--cache-budget"] {
      XCTAssertNoThrow(try Prune.parseAsRoot([option, String(maxSpaceBudget)]))
      for spaceBudget in [maxSpaceBudget + 1, UInt.max] {
        XCTAssertThrowsError(try Prune.parseAsRoot([option, String(spaceBudget)]), "\(option) \(spaceBudget)") { error in
          XCTAssertEqual(Prune.message(for: error), "--space-budget cannot be more than 17179869183 gigabytes")
        }
      }
    }
  }

  func testCloneRejectsExistingDestinationUnlessOverwriteIsRequested() async throws {
    try await withTemporaryTartHome {
      let source = try makeStandaloneVM(named: "source", diskContents: "source")
      let destination = try makeStandaloneVM(named: "destination", diskContents: "existing")

      let command = try Clone.parseAsRoot(["source", "destination"]) as! Clone

      do {
        try await command.run()
        XCTFail("expected cloning over an existing VM to be rejected")
      } catch let error as ValidationError {
        XCTAssertEqual(error.message, "VM \"destination\" already exists, use --overwrite to replace it")
      }

      XCTAssertEqual(try Data(contentsOf: destination.diskURL), Data("existing".utf8))
      XCTAssertTrue(FileManager.default.fileExists(atPath: source.diskURL.path))

      let overwriteCommand = try Clone.parseAsRoot(["--overwrite", "source", "destination"]) as! Clone
      try await overwriteCommand.run()

      XCTAssertEqual(try Data(contentsOf: destination.diskURL), Data("source".utf8))
    }
  }

  func testImportRejectsExistingDestinationUnlessOverwriteIsRequested() async throws {
    try await withTemporaryTartHome {
      let source = try makeStandaloneVM(named: "source", diskContents: "source")
      let destination = try makeStandaloneVM(named: "destination", diskContents: "existing")
      let archiveURL = try temporaryDirectory().appendingPathComponent("source.tvm")
      try source.exportToArchive(path: archiveURL.path)

      let command = try Import.parseAsRoot([archiveURL.path, "destination"]) as! Import

      do {
        try await command.run()
        XCTFail("expected importing over an existing VM to be rejected")
      } catch let error as ValidationError {
        XCTAssertEqual(error.message, "VM \"destination\" already exists, use --overwrite to replace it")
      }

      XCTAssertEqual(try Data(contentsOf: destination.diskURL), Data("existing".utf8))

      let overwriteCommand = try Import.parseAsRoot(["--overwrite", archiveURL.path, "destination"]) as! Import
      try await overwriteCommand.run()

      XCTAssertEqual(try Data(contentsOf: destination.diskURL), Data("source".utf8))
    }
  }

  func testCreateRejectsExistingDestination() async throws {
    try await withTemporaryTartHome {
      let destination = try makeStandaloneVM(named: "destination", diskContents: "existing")

      let command = try Create.parseAsRoot(["--linux", "destination"]) as! Create

      do {
        try await command.run()
        XCTFail("expected creating over an existing VM to be rejected")
      } catch let error as ValidationError {
        XCTAssertEqual(error.message, "VM \"destination\" already exists, use --overwrite to replace it")
      }

      XCTAssertEqual(try Data(contentsOf: destination.diskURL), Data("existing".utf8))
    }
  }

  func testRenameRejectsRunningVM() async throws {
    try await withTemporaryTartHome {
      let vmDir = try makeStandaloneVM(named: "vm", diskContents: "vm")

      // Hold the VM's PID lock from another process, like "tart run" does
      let holder = Process()
      holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
      holder.arguments = [
        "-MFcntl", "-e",
        #"open(my $f, "+<", shift) or die; fcntl($f, F_SETLK, pack("qqiss", 0, 0, 0, F_WRLCK, SEEK_SET)) or die; $| = 1; print "locked\n"; sleep"#,
        vmDir.configURL.path,
      ]
      let stdout = Pipe()
      holder.standardOutput = stdout
      try holder.run()
      defer {
        holder.terminate()
        holder.waitUntilExit()
      }
      _ = stdout.fileHandleForReading.availableData

      do {
        try await Rename.parse(["vm", "renamed"]).run()
        XCTFail("expected renaming a running VM to be rejected")
      } catch let error as RuntimeError {
        XCTAssertEqual(error.description, "VM \"vm\" is running")
      }

      XCTAssertTrue(try VMStorageLocal().exists("vm"))
      XCTAssertFalse(try VMStorageLocal().exists("renamed"))
    }
  }

  func testRejectsEmptyVMName() throws {
    try withTemporaryTartHome {
      let source = try makeStandaloneVM(named: "source", diskContents: "source")
      let other = try makeStandaloneVM(named: "other", diskContents: "other")

      XCTAssertThrowsError(try Create.parse(["--linux", ""]))
      XCTAssertThrowsError(try Clone.parse(["--overwrite", "source", ""]))
      XCTAssertThrowsError(try Import.parse(["--overwrite", "source.tvm", ""]))
      XCTAssertThrowsError(try Rename.parse(["source", ""]))
      XCTAssertThrowsError(try Set.parse(["", "--cpu", "4"]))

      let storage = try VMStorageLocal()
      XCTAssertThrowsError(try storage.move("", from: VMDirectory.temporary())) { error in
        XCTAssertEqual((error as? RuntimeError)?.description, "VM name cannot be empty")
      }
      XCTAssertThrowsError(try storage.rename("source", "")) { error in
        XCTAssertEqual((error as? RuntimeError)?.description, "VM name cannot be empty")
      }

      XCTAssertEqual(try Data(contentsOf: source.diskURL), Data("source".utf8))
      XCTAssertEqual(try Data(contentsOf: other.diskURL), Data("other".utf8))
    }
  }

  func testClonePreservesIncompleteDestination() async throws {
    try await withTemporaryTartHome {
      _ = try makeStandaloneVM(named: "source", diskContents: "source")
      let storage = try VMStorageLocal()
      let destination = storage.baseURL.appendingPathComponent("destination", isDirectory: true)
      try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
      let diskURL = destination.appendingPathComponent("disk.img")
      try Data("existing".utf8).write(to: diskURL)
      XCTAssertFalse(storage.exists("destination"))

      // Check both a local source and rejection before any remote registry access.
      for source in ["source", "invalid.invalid/image:latest"] {
        let command = try Clone.parseAsRoot([source, "destination"]) as! Clone
        do {
          try await command.run()
          XCTFail("expected an incomplete destination to be preserved")
        } catch let error as ValidationError {
          XCTAssertEqual(error.message, "VM \"destination\" already exists, use --overwrite to replace it")
        }
        XCTAssertEqual(try Data(contentsOf: diskURL), Data("existing".utf8))
        XCTAssertFalse(storage.exists("destination"))
      }

      let command = try Clone.parseAsRoot(["--overwrite", "source", "destination"]) as! Clone
      try await command.run()
      XCTAssertEqual(try Data(contentsOf: diskURL), Data("source".utf8))
      XCTAssertTrue(storage.exists("destination"))
    }
  }

  func testSetDiskRejectsStackedVMBeforeSavingConfig() async throws {
    try await withTemporaryTartHome {
      let vmDir = try VMStorageLocal().create("stacked")
      let originalConfig = config()
      try originalConfig.save(toURL: vmDir.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.manifestURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.overlayURL.path, contents: Data()))

      let replacementURL = try temporaryDirectory().appendingPathComponent("replacement.img")
      XCTAssertTrue(FileManager.default.createFile(atPath: replacementURL.path, contents: Data("replacement".utf8)))

      let command = try Set.parseAsRoot([
        "stacked",
        "--cpu", "4",
        "--disk", replacementURL.path,
      ]) as! Set

      do {
        try await command.run()
        XCTFail("expected stacked disk replacement to be rejected")
      } catch let error as ValidationError {
        XCTAssertEqual(error.message, "--disk is not supported for VMs with a stacked disk")
      }

      XCTAssertEqual(try VMConfig(fromURL: vmDir.configURL).cpuCount, originalConfig.cpuCount)
      XCTAssertFalse(FileManager.default.fileExists(atPath: vmDir.diskURL.path))
    }
  }

  func testSetDiskReplacesDiskWhenTartHomeContainsSpaces() async throws {
    let home = try temporaryDirectory().appendingPathComponent("Tart Home", isDirectory: true)
    let previousHome = ProcessInfo.processInfo.environment["TART_HOME"]
    setenv("TART_HOME", home.path, 1)
    defer { restoreEnvironment("TART_HOME", to: previousHome) }

    let vmDir = try makeStandaloneVM(named: "spaces", diskContents: "disk")
    let replacementURL = try temporaryDirectory().appendingPathComponent("replacement.img")
    XCTAssertTrue(FileManager.default.createFile(atPath: replacementURL.path, contents: Data("replacement".utf8)))

    let command = try Set.parseAsRoot(["spaces", "--disk", replacementURL.path]) as! Set
    try await command.run()

    XCTAssertEqual(try Data(contentsOf: vmDir.diskURL), Data("replacement".utf8))
  }

  func testSetPreservesDisplayRefitWhenChangingOtherOptions() async throws {
    try await withTemporaryTartHome {
      let vmDir = try makeStandaloneVM(named: "display-refit", diskContents: "disk")
      var vmConfig = try VMConfig(fromURL: vmDir.configURL)
      vmConfig.displayRefit = false
      try vmConfig.save(toURL: vmDir.configURL)

      let command = try Set.parseAsRoot(["display-refit", "--cpu", "4"]) as! Set
      try await command.run()

      let updatedConfig = try VMConfig(fromURL: vmDir.configURL)
      XCTAssertEqual(updatedConfig.displayRefit, false)
      XCTAssertEqual(updatedConfig.cpuCount, 4)
    }
  }

  func testSetDisplayPixelDensityRejectsLinuxVMBeforeSavingConfig() async throws {
    try await withTemporaryTartHome {
      let vmDir = try makeStandaloneVM(named: "display-ppi", diskContents: "disk")

      let command = try Set.parseAsRoot(["display-ppi", "--cpu", "4", "--display", "2880x1800px@144"]) as! Set

      do {
        try await command.run()
        XCTFail("expected a Linux VM to reject @PPI")
      } catch let error as ValidationError {
        XCTAssertEqual(error.message, "--display with @PPI requires a macOS VM and a resolution in pixels, for example 2880x1800px@144")
      }

      let unchangedConfig = try VMConfig(fromURL: vmDir.configURL)
      XCTAssertEqual(unchangedConfig.cpuCount, config().cpuCount)
      XCTAssertEqual(unchangedConfig.display, VMDisplayConfig())
    }
  }

  func testSetDisplayWithoutPixelDensityResetsIt() async throws {
    try await withTemporaryTartHome {
      let vmDir = try makeStandaloneVM(named: "display-ppi", diskContents: "disk")
      var vmConfig = try VMConfig(fromURL: vmDir.configURL)
      vmConfig.display = VMDisplayConfig(width: 2880, height: 1800, unit: .pixel, pixelsPerInch: 144)
      try vmConfig.save(toURL: vmDir.configURL)

      try await (try Set.parseAsRoot(["display-ppi", "--display", "1920x1200px"]) as! Set).run()
      XCTAssertNil(try VMConfig(fromURL: vmDir.configURL).display.pixelsPerInch)
    }
  }

  func testRemoteAdditionalDiskRetainsTemporaryBackingFileLock() throws {
    try withTemporaryTartHome {
      let storage = try VMStorageOCI()
      let name = try RemoteName("example.com/org/image:latest")
      let cachedImage = try storage.create(name)
      try config().save(toURL: cachedImage.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: cachedImage.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(
        atPath: cachedImage.diskURL.path,
        contents: Data(repeating: 0, count: 4096)
      ))

      do {
        let additionalDisk = try AdditionalDisk(parseFrom: name.description)
        let entriesBeforeGC = try temporaryEntries()
        XCTAssertEqual(entriesBeforeGC.count, 1)

        try Config().gc()
        XCTAssertEqual(try temporaryEntries(), entriesBeforeGC)

        withExtendedLifetime(additionalDisk) {}
      }

      try Config().gc()
      XCTAssertTrue(try temporaryEntries().isEmpty)
    }
  }

  func testRemoteAdditionalDiskHonorsDiskOptions() throws {
    try withTemporaryTartHome {
      let storage = try VMStorageOCI()
      let name = try RemoteName("example.com/org/image:latest")
      let cachedImage = try storage.create(name)
      try config().save(toURL: cachedImage.configURL)
      XCTAssertTrue(FileManager.default.createFile(atPath: cachedImage.nvramURL.path, contents: Data()))
      XCTAssertTrue(FileManager.default.createFile(
        atPath: cachedImage.diskURL.path,
        contents: Data(repeating: 0, count: 4096)
      ))

      let additionalDisk = try AdditionalDisk(parseFrom: "\(name):caching=cached,sync=none")
      let attachment = try XCTUnwrap(additionalDisk.configuration.attachment as? VZDiskImageStorageDeviceAttachment)
      XCTAssertEqual(attachment.cachingMode, .cached)
      XCTAssertEqual(attachment.synchronizationMode, .none)
    }
  }

  func testAdditionalDiskWithoutPathIsRejected() throws {
    for parseFrom in ["", ":", "ro", ":ro"] {
      XCTAssertThrowsError(try AdditionalDisk(parseFrom: parseFrom), "--disk=\"\(parseFrom)\"") { error in
        XCTAssertEqual(
          (error as? ValidationError)?.message,
          "--disk requires a path or URL, e.g. --disk=/path/to/disk.img"
        )
      }
    }
  }

  func testGarbageCollectionPreservesLockedTemporaryDirectory() throws {
    try withTemporaryTartHome {
      let temporaryVMDir = try VMDirectory.temporary()
      let lock = try FileLock(lockURL: temporaryVMDir.baseURL)
      try lock.lock()
      XCTAssertTrue(FileManager.default.createFile(
        atPath: temporaryVMDir.overlayURL.path,
        contents: Data("overlay".utf8)
      ))

      try Config().gc()
      XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryVMDir.overlayURL.path))

      try lock.unlock()
      try Config().gc()
      XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryVMDir.baseURL.path))
    }
  }

  private func assertListSurvivesDeletion(sourceArguments: [String]) async throws {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    // "--quiet" is not covered here: it never probes disks, so there is no lookup to race with.
    for outputArguments in [["--format", "json"], []] {
      try await withTemporaryTartHome {
        // diskutil runs after enumeration, making the deletion race deterministic.
        let previousPath = try installUnavailableDiskutil(beforeFailure: "/bin/rm -rf \"${4%/*}\"")
        defer { restoreEnvironment("PATH", to: previousPath) }

        let local = try VMStorageLocal()
        let oci = try VMStorageOCI()
        for (name, diskFormat) in [("disappearing", DiskImageFormat.asif), ("healthy", .raw)] {
          let remoteName = try RemoteName("example.com/org/\(name)@\(digest)")
          for vmDir in [try local.create(name), try oci.create(remoteName)] {
            var vmConfig = config()
            vmConfig.diskFormat = diskFormat
            try vmConfig.save(toURL: vmDir.configURL)
            XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
            XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data()))
          }
        }

        let arguments = sourceArguments + outputArguments
        let output = try await commandOutput(List.self, arguments)
        let expectedNames = sourceArguments.isEmpty ? ["healthy", "example.com/org/healthy@\(digest)"] :
          [sourceArguments.last == "local" ? "healthy" : "example.com/org/healthy@\(digest)"]
        if outputArguments == ["--format", "json"] {
          let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]])
          XCTAssertEqual(rows.compactMap { $0["Name"] as? String }, expectedNames)
        } else {
          for name in expectedNames {
            XCTAssertTrue(output.contains(name))
          }
          XCTAssertFalse(output.contains("disappearing"))
        }
      }
    }
  }

  private func config() -> VMConfig {
    VMConfig(
      platform: Linux(),
      cpuCountMin: 2,
      memorySizeMin: 512 * 1024 * 1024,
      diskFormat: .raw
    )
  }

  private func makeStandaloneVM(named name: String, diskContents: String) throws -> VMDirectory {
    let vmDir = try VMStorageLocal().create(name)
    try config().save(toURL: vmDir.configURL)
    XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.nvramURL.path, contents: Data()))
    XCTAssertTrue(FileManager.default.createFile(atPath: vmDir.diskURL.path, contents: Data(diskContents.utf8)))
    return vmDir
  }

  private func temporaryEntries() throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: Config().tartTmpDir,
      includingPropertiesForKeys: nil
    )
  }

  private func installUnavailableDiskutil(beforeFailure: String = "") throws -> String? {
    let binDirectory = try temporaryDirectory()
    let diskutilURL = binDirectory.appendingPathComponent("diskutil")
    let script = """
    #!/bin/sh
    \(beforeFailure)
    echo 'Resource temporarily unavailable' >&2
    exit 1
    """
    try script.write(to: diskutilURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diskutilURL.path)
    let previousPath = ProcessInfo.processInfo.environment["PATH"]
    setenv("PATH", binDirectory.path, 1)
    return previousPath
  }

  private func commandOutput<Command: AsyncParsableCommand>(
    _ commandType: Command.Type,
    _ arguments: [String]
  ) async throws -> String {
    let outputURL = try temporaryDirectory().appendingPathComponent("stdout")
    XCTAssertTrue(FileManager.default.createFile(atPath: outputURL.path, contents: nil))
    let output = try FileHandle(forWritingTo: outputURL)
    defer { try? output.close() }

    fflush(stdout)
    let savedStdout = dup(STDOUT_FILENO)
    defer {
      fflush(stdout)
      dup2(savedStdout, STDOUT_FILENO)
      close(savedStdout)
    }
    dup2(output.fileDescriptor, STDOUT_FILENO)
    var command = try Command.parseAsRoot(arguments) as! Command
    try await command.run()
    fflush(stdout)
    return try String(contentsOf: outputURL, encoding: .utf8)
  }

  private func withTemporaryTartHome(_ body: () throws -> Void) throws {
    let home = try temporaryDirectory()
    let previousHome = ProcessInfo.processInfo.environment["TART_HOME"]
    setenv("TART_HOME", home.path, 1)
    defer { restoreEnvironment("TART_HOME", to: previousHome) }

    try body()
  }

  private func withTemporaryTartHome(_ body: () async throws -> Void) async throws {
    let home = try temporaryDirectory()
    let previousHome = ProcessInfo.processInfo.environment["TART_HOME"]
    setenv("TART_HOME", home.path, 1)
    defer { restoreEnvironment("TART_HOME", to: previousHome) }

    try await body()
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: url)
    }

    return url
  }

  private func restoreEnvironment(_ name: String, to value: String?) {
    if let value {
      setenv(name, value, 1)
    } else {
      unsetenv(name)
    }
  }
}
