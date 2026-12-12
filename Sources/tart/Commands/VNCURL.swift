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

    // Whether the last poll was denied the storage lock
    var storageBusy = false

    while true {
      switch try pollVNCURL(vmDir: vmDir) {
      case .connected(let vncURL):
        print(vncURL)
        return
      case .waiting:
        storageBusy = false
      case .storageBusy:
        storageBusy = true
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

    if storageBusy {
      throw RuntimeError.Generic("timed out waiting for the storage lock, another tart operation is busy (it is held for the entire VM startup, including remote --dir downloads)")
    }

    throw RuntimeError.Generic("no VNC connection string found, was the VM started with --vnc or --vnc-experimental?")
  }

  /// The outcome of a single attempt to read a VM's connection document.
  private enum PollResult {
    /// The VM is running and has published its connection string.
    case connected(String)
    /// The VM is not running, or has not published its connection string yet.
    case waiting
    /// Another tart operation holds the storage lock, so nothing could be
    /// checked without risking a stale read.
    case storageBusy
  }

  /// Reads the vncloc document of a running VM.
  ///
  /// The check and read happen under the same storage lock that "tart run"
  /// holds from acquiring the VM's PID lock through deleting the stale
  /// document left behind by a SIGKILLed run, so a poll never returns the
  /// previous run's port and passphrase for a VM that is restarting.
  ///
  /// The lock is taken without blocking though, since "tart run" holds it for
  /// the entire startup, including downloading uncached remote --dir
  /// archives, which can take minutes. A contended lock is reported as
  /// .storageBusy instead, keeping the --wait deadline as the only bound on
  /// how long the caller polls.
  private func pollVNCURL(vmDir: VMDirectory) throws -> PollResult {
    let storageLock = try FileLock(lockURL: Config().tartHomeDir)
    guard try storageLock.trylock() else {
      return .storageBusy
    }
    defer { withExtendedLifetime(storageLock) {} }

    guard try vmDir.running() else {
      return .waiting
    }

    guard let vncURL = try? vmDir.readVNCURL() else {
      return .waiting
    }

    return .connected(vncURL)
  }
}
