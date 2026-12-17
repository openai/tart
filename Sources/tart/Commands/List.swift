import ArgumentParser
import Dispatch
import SwiftUI

fileprivate struct VMInfo: Encodable {
  let Source: String
  let Name: String
  let Disk: HumanReadableByteCount
  let Size: HumanReadableByteCount
  let Accessed: String
  let Running: Bool
  let State: String
}

struct List: AsyncParsableCommand {
  static var configuration = CommandConfiguration(commandName: "list", abstract: "List created VMs", aliases: ["ls"])

  @Option(help: ArgumentHelp("Only display VMs from the specified source (e.g. --source local, --source oci)."))
  var source: String?

  @Option(help: "Output format: text or json", completion: .list(["text", "json"]))
  var format: Format = .text

  @Flag(name: [.short, .long], help: ArgumentHelp("Only display VM names and skip disk size lookups."))
  var quiet: Bool = false

  func validate() throws {
    guard let source = source else {
      return
    }

    if !["local", "oci"].contains(source) {
      throw ValidationError("'\(source)' is not a valid <source>")
    }
  }

  func run() async throws {
    if quiet {
      // Names come straight from storage enumeration: probing each VM's disk
      // ("diskutil image info" for ASIF disks) is slow and only needed for the full listing.
      for name in try names() {
        print(name)
      }
      return
    }

    var infos: [VMInfo] = []

    if source == nil || source == "local" {
      infos += sortedInfos(try VMStorageLocal().list().compactMap { (name, vmDir) -> VMInfo? in
        do {
          return try VMInfo(
            Source: "local",
            Name: name,
            // ASIF capacity lookup can fail while a running VM holds the disk open.
            Disk: HumanReadableByteCount(try? vmDir.diskSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Size: HumanReadableByteCount(try vmDir.allocatedSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Accessed: formatAccessDate(try vmDir.accessDate()),
            Running: vmDir.running(),
            State: vmDir.state().rawValue
          )
        } catch {
          // A VM can disappear after storage enumeration when another process deletes it.
          if error.isFileNotFound() {
            return nil
          }
          throw error
        }
      })
    }

    if source == nil || source == "oci" {
      infos += sortedInfos(try VMStorageOCI().list().compactMap { (name, vmDir, _) -> VMInfo? in
        do {
          return try VMInfo(
            Source: "OCI",
            Name: name,
            Disk: HumanReadableByteCount(try? vmDir.diskSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Size: HumanReadableByteCount(try vmDir.allocatedSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Accessed: formatAccessDate(try vmDir.accessDate()),
            Running: vmDir.running(),
            State: vmDir.state().rawValue
          )
        } catch {
          // A VM can disappear after storage enumeration when another process deletes it.
          if error.isFileNotFound() {
            return nil
          }
          throw error
        }
      })
    }

    print(format.renderList(infos))
  }

  private func names() throws -> [String] {
    var names: [String] = []

    if source == nil || source == "local" {
      names += try VMStorageLocal().list().map { name, _ in name }.sorted()
    }

    if source == nil || source == "oci" {
      names += try VMStorageOCI().list().map { name, _, _ in name }.sorted()
    }

    return names
  }

  private func sortedInfos(_ infos: [VMInfo]) -> [VMInfo] {
    infos.sorted(by: { left, right in left.Name < right.Name })
  }

  private func formatAccessDate(_ accessDate: Date) -> String {
    switch format {
    case .text:
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .full
      return formatter.localizedString(for: accessDate, relativeTo: Date())
    case .json:
      let formatter = ISO8601DateFormatter()
      return formatter.string(from: accessDate)
    }
  }
}
