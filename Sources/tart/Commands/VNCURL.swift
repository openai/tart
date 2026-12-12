import ArgumentParser
import Foundation

struct VNCURL: AsyncParsableCommand {
  static var configuration = CommandConfiguration(
    commandName: "vnc-url",
    abstract: "Get a running VM's VNC connection string",
    discussion: "Prints the connection string of the VNC server enabled by `tart run --vnc` or `tart run --vnc-experimental`."
  )

  @Argument(help: "VM name", completion: .custom(completeLocalMachines))
  var name: String

  @Option(help: "Number of seconds to wait for a potential VM booting")
  var wait: UInt16 = 0

  func run() async throws {
    let vmDir = try VMStorageLocal().open(name)

    // A stopped VM's VNC server is gone, even if a SIGKILLed "tart run"
    // left the connection file behind
    guard try vmDir.running() else {
      throw RuntimeError.VMNotRunning(name)
    }

    let waitUntil = Calendar.current.date(byAdding: .second, value: Int(wait), to: Date.now)!

    repeat {
      if let data = try? Data(contentsOf: vmDir.vnclocFile),
         let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
         let vncURL = (propertyList as? [String: Any])?["URL"] as? String {
        print(vncURL)
        return
      }

      // wait up to a second before polling again, but don't sleep past the deadline
      let remaining = waitUntil.timeIntervalSinceNow
      if remaining > 0 {
        try await Task.sleep(nanoseconds: UInt64(min(remaining, 1) * 1_000_000_000))
      }
    } while Date.now < waitUntil

    throw RuntimeError.Generic("no VNC connection string found, was the VM started with --vnc or --vnc-experimental?")
  }
}
