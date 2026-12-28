import ArgumentParser
import Dispatch
import Foundation
import SwiftUI
import Virtualization

struct Create: AsyncParsableCommand {
  static var configuration = CommandConfiguration(abstract: "Create a VM")

  @Argument(help: "VM name")
  var name: String

  @Option(help: ArgumentHelp("create a macOS VM using path to the IPSW file or URL (or \"latest\", to fetch the latest supported IPSW automatically)", valueName: "path"), completion: .file())
  var fromIPSW: String?

  @Flag(help: "create a Linux VM")
  var linux: Bool = false

  @Flag(help: "restore macOS without a guest network adapter")
  var noNetwork: Bool = false

  var restoreNetwork: Network {
    noNetwork ? NetworkNone() : NetworkShared()
  }

  @Option(help: ArgumentHelp("Disk size in GB"))
  var diskSize: UInt16 = 50

  @Option(help: ArgumentHelp("Disk image format", discussion: "ASIF format provides better performance but requires macOS 26 Tahoe or later"))
  var diskFormat: DiskImageFormat = .raw

  @Flag(help: "overwrite an existing local VM")
  var overwrite: Bool = false

  func validate() throws {
    try validateLocalName(name)

    if fromIPSW == nil && !linux {
      throw ValidationError("Please specify either a --from-ipsw or --linux option!")
    }
    if noNetwork && linux {
      throw ValidationError("--no-network requires a macOS restore with --from-ipsw.")
    }
    #if arch(x86_64)
      if fromIPSW != nil {
        throw ValidationError("Only Linux VMs are supported on Intel!")
      }
    #endif

    // Validate disk format support
    if !diskFormat.isSupported {
      throw ValidationError("Disk format '\(diskFormat.rawValue)' is not supported on this system.")
    }
  }

  func run() async throws {
    let localStorage = try VMStorageLocal()

    try rejectExistingDestination(localStorage)

    let tmpVMDir = try VMDirectory.temporary()

    // Lock the temporary VM directory to prevent it's garbage collection
    let tmpVMDirLock = try FileLock(lockURL: tmpVMDir.baseURL)
    try tmpVMDirLock.lock()

    try await withTaskCancellationHandler(operation: {
      #if arch(arm64)
        if let fromIPSW = fromIPSW {
          let ipswURL: URL

          if fromIPSW == "latest" {
            defaultLogger.appendNewLine("Looking up the latest supported IPSW...")

            let image = try await withCheckedThrowingContinuation { continuation in
              VZMacOSRestoreImage.fetchLatestSupported() { result in
                continuation.resume(with: result)
              }
            }

            ipswURL = image.url
          } else if fromIPSW.starts(with: "http://") || fromIPSW.starts(with: "https://") {
            ipswURL = URL(string: fromIPSW)!
          } else {
            ipswURL = URL(fileURLWithPath: NSString(string: fromIPSW).expandingTildeInPath)
          }

          _ = try await VM(vmDir: tmpVMDir, ipswURL: ipswURL, diskSizeGB: diskSize, diskFormat: diskFormat,
                           network: restoreNetwork)
        }
      #endif

      if linux {
        _ = try await VM.linux(vmDir: tmpVMDir, diskSizeGB: diskSize, diskFormat: diskFormat)
      }

      // Publish under the same lock that run holds while opening VM files.
      let storageLock = try FileLock(lockURL: Config().tartHomeDir)
      try storageLock.lock()
      defer { withExtendedLifetime(storageLock) {} }
      try rejectExistingDestination(localStorage)
      try localStorage.move(name, from: tmpVMDir)
    }, onCancel: {
      try? FileManager.default.removeItem(at: tmpVMDir.baseURL)
    })
  }

  private func rejectExistingDestination(_ localStorage: VMStorageLocal) throws {
    let destinationURL = localStorage.baseURL.appendingPathComponent(name, isDirectory: true)
    if !overwrite && FileManager.default.fileExists(atPath: destinationURL.path) {
      throw ValidationError("VM \"\(name)\" already exists, use --overwrite to replace it")
    }
  }
}
