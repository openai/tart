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
    // Whether the last poll found a connection document that the process
    // currently holding the VM's PID lock does not own
    var staleDocument = false

    while true {
      switch try pollVNCURL(vmDir: vmDir) {
      case .connected(let vncURL):
        print(vncURL)
        return
      case .waiting:
        storageBusy = false
        staleDocument = false
      case .stale:
        storageBusy = false
        staleDocument = true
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

    if staleDocument {
      throw RuntimeError.Generic("the VNC connection string on disk was left behind by a previous run of VM \"\(name)\" and does not belong to the process currently holding its lock")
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
    /// A connection document is on disk, but the process holding the VM's
    /// PID lock is not the run that wrote it, so it belongs to a dead run
    /// and another command merely holds the lock (e.g. "tart push").
    case stale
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
  /// Holding the PID lock alone does not prove that the VM is running
  /// though: other commands lock "config.json" too, notably "tart push"
  /// while it hashes and uploads a stacked VM's disk layers. The document's
  /// stamped owner (see VMDirectory.writeVNCURL) is therefore required to
  /// match the process that holds the lock right now, identified by PID and
  /// start time, before its connection string is reported.
  ///
  /// The storage lock is taken without blocking though, since "tart run"
  /// holds it for the entire startup, including downloading uncached remote
  /// --dir archives, which can take minutes. A contended lock is reported as
  /// .storageBusy instead, keeping the --wait deadline as the only bound on
  /// how long the caller polls.
  private func pollVNCURL(vmDir: VMDirectory) throws -> PollResult {
    let storageLock = try FileLock(lockURL: Config().tartHomeDir)
    guard try storageLock.trylock() else {
      return .storageBusy
    }
    defer { withExtendedLifetime(storageLock) {} }

    // The same tolerance as running(): a PID lock that cannot be opened or
    // inspected (e.g. a race with "tart delete") just means "not running".
    guard let lock = try? vmDir.lock(), let holderPID = try? lock.pid(), holderPID != 0 else {
      return .waiting
    }

    guard let connection = try? vmDir.readVNCConnection() else {
      return .waiting
    }

    // The owner must be the process holding the lock right now, and the very
    // same process instance rather than one that recycled its PID since.
    guard connection.owner == ProcessIdentity.current(pid: holderPID) else {
      return .stale
    }

    return .connected(connection.url)
  }
}
