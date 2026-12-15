import Virtualization
import XCTest
@testable import tart

final class VMStopStateTests: XCTestCase {
  func testShouldStopOnCancellationStopsRunningAndPausedVMs() {
    XCTAssertTrue(VM.shouldStopOnCancellation(for: .running))
    XCTAssertTrue(VM.shouldStopOnCancellation(for: .paused))

    XCTAssertFalse(VM.shouldStopOnCancellation(for: .stopped))
    XCTAssertFalse(VM.shouldStopOnCancellation(for: .error))
    XCTAssertFalse(VM.shouldStopOnCancellation(for: .starting))
    XCTAssertFalse(VM.shouldStopOnCancellation(for: .pausing))
    XCTAssertFalse(VM.shouldStopOnCancellation(for: .resuming))
    XCTAssertFalse(VM.shouldStopOnCancellation(for: .stopping))

    if #available(macOS 14, *) {
      XCTAssertFalse(VM.shouldStopOnCancellation(for: .saving))
      XCTAssertFalse(VM.shouldStopOnCancellation(for: .restoring))
    }
  }
}
