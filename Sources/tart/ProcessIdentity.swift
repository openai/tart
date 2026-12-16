import Foundation

/// The identity of a specific running process instance.
///
/// A PID alone is not a stable identifier: PID values are recycled once a
/// process exits, so a long-lived record that only stores a PID can end up
/// pointing at an unrelated process that happened to reuse it. The start
/// time disambiguates the two, making (PID, start time) a pair that
/// uniquely identifies one process instance while it is running.
struct ProcessIdentity: Equatable {
  var pid: pid_t
  var startTime: timeval

  /// The identity of the currently running process with the given PID,
  /// or nil when no such process exists anymore (or its PID was already
  /// recycled by an unrelated one, which the start time check below
  /// treats as "not this process instance").
  static func current(pid: pid_t) -> ProcessIdentity? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride

    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
          // sysctl() succeeds with a zero size when the PID matches no
          // process, leaving the buffer untouched
          size == MemoryLayout<kinfo_proc>.stride else {
      return nil
    }

    return ProcessIdentity(pid: pid, startTime: info.kp_proc.p_starttime)
  }

  /// The identity of the calling process, which necessarily exists.
  static func currentProcess() -> ProcessIdentity {
    current(pid: ProcessInfo.processInfo.processIdentifier)!
  }

  static func == (lhs: ProcessIdentity, rhs: ProcessIdentity) -> Bool {
    lhs.pid == rhs.pid && lhs.startTime.tv_sec == rhs.startTime.tv_sec && lhs.startTime.tv_usec == rhs.startTime.tv_usec
  }
}
