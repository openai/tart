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

// JSON output also carries the VM configuration, using the same field names
// and units as "tart get --format json". The text table keeps its columns.
fileprivate struct VMInfoWithConfig: Encodable {
  let info: VMInfo
  let OS: OS?
  let CPU: Int?
  let Memory: UInt64?

  enum CodingKeys: String, CodingKey {
    case OS, CPU, Memory
  }

  init(_ info: VMInfo, _ vmConfig: VMConfig?) {
    self.info = info
    self.OS = vmConfig?.os
    self.CPU = vmConfig?.cpuCount
    self.Memory = vmConfig.map { $0.memorySize / 1024 / 1024 }
  }

  func encode(to encoder: Encoder) throws {
    try info.encode(to: encoder)

    // Encode explicit nulls for an unreadable config, like "Disk" does.
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(OS, forKey: .OS)
    try container.encode(CPU, forKey: .CPU)
    try container.encode(Memory, forKey: .Memory)
  }
}

struct List: AsyncParsableCommand {
  static var configuration = CommandConfiguration(abstract: "List created VMs")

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

    var entries: [(info: VMInfo, vmDir: VMDirectory)] = []

    if source == nil || source == "local" {
      entries += sortedEntries(try VMStorageLocal().list().compactMap { (name, vmDir) -> (info: VMInfo, vmDir: VMDirectory)? in
        do {
          return (try VMInfo(
            Source: "local",
            Name: name,
            // ASIF capacity lookup can fail while a running VM holds the disk open.
            Disk: HumanReadableByteCount(try? vmDir.diskSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Size: HumanReadableByteCount(try vmDir.allocatedSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Accessed: formatAccessDate(try vmDir.accessDate()),
            Running: vmDir.running(),
            State: vmDir.state().rawValue
          ), vmDir)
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
      entries += sortedEntries(try VMStorageOCI().list().compactMap { (name, vmDir, _) -> (info: VMInfo, vmDir: VMDirectory)? in
        do {
          return (try VMInfo(
            Source: "OCI",
            Name: name,
            Disk: HumanReadableByteCount(try? vmDir.diskSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Size: HumanReadableByteCount(try vmDir.allocatedSizeBytes()) { $0 / 1000 / 1000 / 1000 },
            Accessed: formatAccessDate(try vmDir.accessDate()),
            Running: vmDir.running(),
            State: vmDir.state().rawValue
          ), vmDir)
        } catch {
          // A VM can disappear after storage enumeration when another process deletes it.
          if error.isFileNotFound() {
            return nil
          }
          throw error
        }
      })
    }

    switch format {
    case .text:
      print(format.renderList(entries.map { $0.info }))
    case .json:
      // A VM whose config can't be read is still listed, with null OS, CPU and Memory.
      print(format.renderList(entries.map { entry in
        VMInfoWithConfig(entry.info, try? VMConfig(fromURL: entry.vmDir.configURL))
      }))
    }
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

  private func sortedEntries(_ entries: [(info: VMInfo, vmDir: VMDirectory)]) -> [(info: VMInfo, vmDir: VMDirectory)] {
    entries.sorted(by: { left, right in left.info.Name < right.info.Name })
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
