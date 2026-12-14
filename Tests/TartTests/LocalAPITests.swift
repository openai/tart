import Foundation
import XCTest
@testable import tart

final class LocalAPITests: XCTestCase {
  func testRequiresPrivateSocketDirectory() throws {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    let arguments = ["--socket", parent.appendingPathComponent("api.sock").path]
    XCTAssertNoThrow(try Serve.parse(arguments))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
    XCTAssertThrowsError(try Serve.parse(arguments))
    XCTAssertThrowsError(try Serve.parse(["--socket", "relative.sock"]))
  }

  func testAllowedCommands() {
    for (action, expected) in [
      ("create", ["create", "--linux", "vm"]),
      ("run", ["run", "--no-graphics", "vm"]),
      ("stop", ["stop", "vm"]),
      ("delete", ["delete", "vm"]),
    ] {
      XCTAssertEqual(LocalAPI.arguments(["action": action, "name": "vm"]), expected)
    }
    XCTAssertEqual(LocalAPI.arguments(["action": "clone", "source": "base", "name": "vm"]),
                   ["clone", "base", "vm"])
  }

  func testRejectsUnsafeArguments() {
    for name in ["", ".", "..", "/tmp/vm", "host/image", "--help", "vm\0"] {
      XCTAssertNil(LocalAPI.arguments(["action": "delete", "name": name]))
      XCTAssertNil(LocalAPI.arguments(["action": "clone", "source": name, "name": "vm"]))
    }
    XCTAssertNil(LocalAPI.arguments(["action": "exec", "name": "vm"]))
    XCTAssertNil(LocalAPI.arguments(["action": "run", "name": "vm", "args": "--vnc"]))
  }

  func testOperationLifecycle() async throws {
    for (command, expected) in [("/usr/bin/true", "succeeded"), ("/usr/bin/false", "failed")] {
      let api = LocalAPI(executable: URL(fileURLWithPath: command))
      let body = Data(#"{"action":"stop","name":"test"}"#.utf8)
      let (status, accepted) = await api.handle(.POST, "/v1/operations", body)
      XCTAssertEqual(status, .accepted)
      let id = try XCTUnwrap(accepted["id"] as? String)
      var state: String?
      for _ in 0..<100 {
        let (_, result) = await api.handle(.GET, "/v1/operations/" + id, Data())
        state = result["state"] as? String
        if state != "running" { break }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertEqual(state, expected)
    }
  }

  func testStructuredErrors() async {
    let api = LocalAPI(executable: URL(fileURLWithPath: "/does/not/exist"))
    let bad = await api.handle(.POST, "/v1/operations", Data())
    XCTAssertEqual(bad.0, .badRequest)
    let unknown = await api.handle(.GET, "/v1/operations/absent", Data())
    XCTAssertEqual(unknown.0, .notFound)
    let failure = await api.handle(.POST, "/v1/operations", Data(#"{"action":"run","name":"vm"}"#.utf8))
    XCTAssertEqual(failure.1["error"] as? String, "launch_failed")
  }
}
