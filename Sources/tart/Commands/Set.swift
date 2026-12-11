import ArgumentParser
import Foundation
import Virtualization

struct Set: AsyncParsableCommand {
  static var configuration = CommandConfiguration(commandName: "set", abstract: "Modify VM's configuration")

  @Argument(help: "VM name", completion: .custom(completeLocalMachines))
  var name: String

  @Option(help: "Number of VM CPUs")
  var cpu: UInt16?

  @Option(help: "VM memory size in megabytes")
  var memory: UInt64?

  @Option(help: "VM display resolution in a format of WIDTHxHEIGHT[pt|px][@PPI]. For example, 1200x800, 1200x800pt, 1920x1080px or 2880x1800px@144. Units are treated as hints and default to \"pt\" (points) for macOS VMs and \"px\" (pixels) for Linux VMs when not specified. The optional @PPI sets the pixel density in pixels per inch, defaults to 72, and needs a macOS VM with a resolution in pixels.")
  var display: VMDisplayConfig?

  @Flag(inversion: .prefixedNo, help: ArgumentHelp("Whether to automatically reconfigure the VM's display to fit the window"))
  var displayRefit: Bool? = nil

  @Option(help: ArgumentHelp("MAC address to use."))
  var mac: String?

  @Flag(help: ArgumentHelp("Generate a new random MAC address for the VM."))
  var randomMAC: Bool = false

  #if arch(arm64)
    @Flag(help: ArgumentHelp("Generate a new random serial number for the macOS VM."))
  #endif
  var randomSerial: Bool = false

  @Option(help: ArgumentHelp("Replace the VM's disk contents with the disk contents at path.", valueName: "path"))
  var disk: String?

  @Option(help: ArgumentHelp("Resize the VMs disk to the specified size in GB (note that the disk size can only be increased to avoid losing data)",
                             discussion: """
                             Growing the virtual disk does not guarantee that the guest filesystem grows.
                             See https://tart.run/faq/#disk-resizing for more details.
                             """))
  var diskSize: UInt16?

  func validate() throws {
    try validateLocalName(name)

    if randomMAC && mac != nil {
      throw ValidationError("--random-mac and --mac are mutually exclusive")
    }

    try validateGreaterThanZero(cpu, option: "cpu")
    try validateGreaterThanZero(memory, option: "memory")
    try validateGreaterThanZero(diskSize, option: "disk-size")
  }

  func run() async throws {
    let vmDir = try VMStorageLocal().open(name)

    // Replacing disk.img would leave a stacked VM with both disk.img and
    // overlay.asif, which is not a supported local layout. Reject before
    // saving any other requested configuration changes.
    if disk != nil, vmDir.isStackedVM {
      throw ValidationError("--disk is not supported for VMs with a stacked disk")
    }

    var vmConfig = try VMConfig(fromURL: vmDir.configURL)

    if let cpu = cpu {
      try vmConfig.setCPU(cpuCount: Int(cpu))
    }

    if let memory = memory {
      try vmConfig.setMemory(memorySize: memory * 1024 * 1024)
    }

    if let display = display {
      if display.pixelsPerInch != nil, vmConfig.os != .darwin || display.unit != .pixel {
        throw ValidationError("--display with @PPI requires a macOS VM and a resolution in pixels, for example 2880x1800px@144")
      }
      if (display.width > 0) {
        vmConfig.display.width = display.width
      }
      if (display.height > 0) {
        vmConfig.display.height = display.height
      }
      vmConfig.display.unit = display.unit
      vmConfig.display.pixelsPerInch = display.pixelsPerInch
    }

    if let displayRefit = displayRefit {
      vmConfig.displayRefit = displayRefit
    }

    if let mac = mac {
      if let macAddress = VZMACAddress.init(string: mac), macAddress.isUnicastAddress {
        vmConfig.macAddress = macAddress
      } else {
        throw ValidationError("'\(mac)' is not a valid unicast MAC address")
      }
    }

    if randomMAC {
      vmConfig.macAddress = VZMACAddress.randomLocallyAdministered()
    }

    #if arch(arm64)
      if randomSerial, let oldPlatform = vmConfig.platform as? Darwin {
        vmConfig.platform = Darwin(ecid: VZMacMachineIdentifier(), hardwareModel: oldPlatform.hardwareModel)
      }
    #endif

    try vmConfig.save(toURL: vmDir.configURL)

    if let disk = disk {
      let temporaryDiskURL = try Config().tartTmpDir.appendingPathComponent("set-disk-\(UUID().uuidString)")

      try FileManager.default.copyItem(atPath: disk, toPath: temporaryDiskURL.path(percentEncoded: false))

      _ = try FileManager.default.replaceItemAt(vmDir.diskURL, withItemAt: temporaryDiskURL)
    }

    if diskSize != nil {
      try vmDir.resizeDisk(diskSize!)
    }
  }
}

extension VMDisplayConfig: ExpressibleByArgument {
  public init?(argument: String) {
    var argument = argument
    var unit: Unit? = nil
    var pixelsPerInch: Int? = nil

    if let separator = argument.lastIndex(of: "@") {
      guard let value = Int(argument[argument.index(after: separator)...]), value > 0 else {
        return nil
      }
      pixelsPerInch = value
      argument = String(argument[..<separator])
    }

    if argument.hasSuffix(Unit.pixel.rawValue) {
      argument = String(argument.dropLast(Unit.pixel.rawValue.count))
      unit = Unit.pixel
    } else if argument.hasSuffix(Unit.point.rawValue) {
      argument = String(argument.dropLast(Unit.point.rawValue.count))
      unit = Unit.point
    }

    let parts = argument.components(separatedBy: "x").map {
      Int($0) ?? 0
    }
    if pixelsPerInch != nil, parts.count != 2 || parts.contains(where: { $0 <= 0 }) {
      return nil
    }
    self = VMDisplayConfig(
      width: parts[safe: 0] ?? 0,
      height: parts[safe: 1] ?? 0,
      unit: unit,
      pixelsPerInch: pixelsPerInch,
    )
  }
}
