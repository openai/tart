import Semaphore
import Virtualization

struct NetworkNone: Network {
  func attachments() -> [VZNetworkDeviceAttachment] {
    []
  }

  func run(_ sema: AsyncSemaphore) throws {}

  func stop() async throws {}
}
