import Foundation
import Semaphore
import Virtualization

class NetworkShared: Network {
  private let vmnetAttachment: VZNetworkDeviceAttachment?

  init() {
    vmnetAttachment = nil
  }

  init(mtu: UInt32) throws {
    guard #available(macOS 26, *) else {
      throw RuntimeError.Generic("--net-mtu with shared networking requires macOS 26 (Tahoe) or newer")
    }

    let network = try createVmnetNetwork(mode: .VMNET_SHARED_MODE, mtu: mtu, description: "shared networking")
    defer { Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(network)).release() }

    vmnetAttachment = VZVmnetNetworkDeviceAttachment(network: network)
  }

  func attachments() -> [VZNetworkDeviceAttachment] {
    [vmnetAttachment ?? VZNATNetworkDeviceAttachment()]
  }

  func run(_ sema: AsyncSemaphore) throws {
    // no-op, only used for Softnet
  }

  func stop() async throws {
    // no-op, only used for Softnet
  }
}
