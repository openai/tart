import Semaphore
import Virtualization

final class NetworkCombined: Network {
  private let networks: [Network]

  init(_ networks: [Network]) {
    self.networks = networks
  }

  func attachments() -> [VZNetworkDeviceAttachment] {
    networks.flatMap { $0.attachments() }
  }

  func run(_ sema: AsyncSemaphore) throws {
    for network in networks {
      try network.run(sema)
    }
  }

  func stop() async throws {
    for network in networks.reversed() {
      try await network.stop()
    }
  }
}
