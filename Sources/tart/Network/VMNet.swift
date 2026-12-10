import Foundation
import vmnet

@available(macOS 26, *)
func createVmnetNetwork(mode: vmnet_mode_t, mtu: UInt32?, description: String) throws -> vmnet_network_ref {
  var status = vmnet_return_t.VMNET_SUCCESS
  guard let configuration = vmnet_network_configuration_create(mode, &status) else {
    throw RuntimeError.Generic("Failed to create a vmnet configuration for \(description): \(status)")
  }
  defer { Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(configuration)).release() }

  if let mtu = mtu {
    let mtuStatus = vmnet_network_configuration_set_mtu(configuration, mtu)
    guard mtuStatus == .VMNET_SUCCESS else {
      throw RuntimeError.Generic("Failed to set MTU \(mtu) for \(description): \(mtuStatus)")
    }
  }

  guard let network = vmnet_network_create(configuration, &status) else {
    var message = "Failed to create a vmnet network for \(description): \(status)"

    if status == .VMNET_NOT_AUTHORIZED {
      message += ". Creating a vmnet network requires root privileges or a properly signed app with the com.apple.vm.networking entitlement."
    }

    throw RuntimeError.Generic(message)
  }

  return network
}
