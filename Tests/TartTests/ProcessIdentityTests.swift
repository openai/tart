import Foundation
import XCTest
@testable import tart

final class ProcessIdentityTests: XCTestCase {

  func testCurrentMatchesTheCallingProcess() throws {
    let pid = ProcessInfo.processInfo.processIdentifier

    XCTAssertEqual(ProcessIdentity.current(pid: pid), ProcessIdentity.currentProcess())
  }

  func testCurrentResolvesExternalProcesses() throws {
    // "sleep" blocks until terminated, so its identity is stable while we check it
    let sleep = Process()
    sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleep.arguments = ["60"]
    try sleep.run()
    defer {
      if sleep.isRunning {
        sleep.terminate()
      }
      sleep.waitUntilExit()
    }

    let identity = try XCTUnwrap(ProcessIdentity.current(pid: sleep.processIdentifier))
    XCTAssertEqual(identity.pid, sleep.processIdentifier)

    // The test process itself is certainly a different process instance
    XCTAssertNotEqual(identity, ProcessIdentity.currentProcess())
  }

  func testCurrentReturnsNilForTerminatedProcess() throws {
    let sleep = Process()
    sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleep.arguments = ["60"]
    try sleep.run()
    defer {
      if sleep.isRunning {
        sleep.terminate()
      }
    }

    // It must resolve while the process is alive
    _ = try XCTUnwrap(ProcessIdentity.current(pid: sleep.processIdentifier))

    sleep.terminate()
    // waitUntilExit() reaps the child, so its entry disappears from the
    // process table and the bare PID no longer resolves to anything
    sleep.waitUntilExit()

    XCTAssertNil(ProcessIdentity.current(pid: sleep.processIdentifier))
  }

  func testIdenticalIdentitiesCompareEqual() {
    let identity = ProcessIdentity(pid: 4242, startTime: timeval(tv_sec: 100, tv_usec: 5))
    XCTAssertEqual(identity, ProcessIdentity(pid: 4242, startTime: timeval(tv_sec: 100, tv_usec: 5)))
    // The same PID with a different start time is a different process instance
    XCTAssertNotEqual(identity, ProcessIdentity(pid: 4242, startTime: timeval(tv_sec: 100, tv_usec: 6)))
    XCTAssertNotEqual(identity, ProcessIdentity(pid: 4243, startTime: timeval(tv_sec: 100, tv_usec: 5)))
  }
}
