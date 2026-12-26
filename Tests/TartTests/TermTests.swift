import XCTest
@testable import tart

final class TermTests: XCTestCase {
  func testGetSizeSkipsRedirectedFileDescriptor() throws {
    let redirected = Pipe().fileHandleForWriting
    let terminal = try openTerminal(width: 132, height: 50)

    let size = try Term.GetSize(of: [redirected.fileDescriptor, terminal.fileDescriptor])

    XCTAssertEqual(size.width, 132)
    XCTAssertEqual(size.height, 50)
  }

  func testGetSizePrefersFirstTerminal() throws {
    let first = try openTerminal(width: 132, height: 50)
    let second = try openTerminal(width: 80, height: 24)

    let size = try Term.GetSize(of: [first.fileDescriptor, second.fileDescriptor])

    XCTAssertEqual(size.width, 132)
    XCTAssertEqual(size.height, 50)
  }

  func testGetSizeFailsWithoutTerminal() throws {
    let pipe = Pipe()

    XCTAssertThrowsError(try Term.GetSize(of: [
      pipe.fileHandleForWriting.fileDescriptor,
      pipe.fileHandleForReading.fileDescriptor,
    ]))
  }

  private func openTerminal(width: UInt16, height: UInt16) throws -> FileHandle {
    var primary: Int32 = -1
    var replica: Int32 = -1
    var size = winsize(ws_row: height, ws_col: width, ws_xpixel: 0, ws_ypixel: 0)

    guard openpty(&primary, &replica, nil, nil, &size) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // The size is only available while the primary side is open
    let primaryHandle = FileHandle(fileDescriptor: primary, closeOnDealloc: true)
    addTeardownBlock { try primaryHandle.close() }

    return FileHandle(fileDescriptor: replica, closeOnDealloc: true)
  }
}
