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

    let waitUntil = Calendar.current.date(byAdding: .second, value: Int(wait), to: Date.now)!

    while true {
      if let vncURL = try currentVNCURL(vmDir: vmDir) {
        print(vncURL)
        return
      }

      let remaining = waitUntil.timeIntervalSinceNow
      guard remaining > 0 else {
        break
      }

      // wait up to a second before polling again, but don't sleep past the deadline
      try await Task.sleep(nanoseconds: UInt64(min(remaining, 1) * 1_000_000_000))
    }

    // "tart run" acquires the PID lock shortly after being started, so we shouldn't
    // report the "not running" state until the wait deadline has passed
    guard try vmDir.running() else {
      throw RuntimeError.VMNotRunning(name)
    }

    throw RuntimeError.Generic("no VNC connection string found, was the VM started with --vnc or --vnc-experimental?")
  }

  /// Reads the vncloc document of a running VM, or nil if the VM is not running
  /// or has not published its connection string yet.
  ///
  /// The check and read happen under the same storage lock that "tart run"
  /// holds from acquiring the VM's PID lock through deleting the stale
  /// document left behind by a SIGKILLed run. Without it, a poll landing
  /// between those two operations would return the previous run's
  /// port and passphrase instead of waiting for the current connection.
  private func currentVNCURL(vmDir: VMDirectory) throws -> String? {
    let storageLock = try FileLock(lockURL: Config().tartHomeDir)
    try storageLock.lock()
    defer { withExtendedLifetime(storageLock) {} }

    guard try vmDir.running() else {
      return nil
    }

    return try? vmDir.readVNCURL()
  }
}
