import XCTest
@testable import tart

final class SSHConfigTests: XCTestCase {
  func testRendersHostEntry() {
    let config = SSHConfig.render(
      entries: [("my-vm", "admin")],
      tartPath: "/opt/homebrew/bin/tart",
      configPath: "/Users/test/.tart/ssh.config"
    )

    XCTAssertTrue(config.contains("#   Include /Users/test/.tart/ssh.config"))
    XCTAssertTrue(config.contains("Host tart-my-vm"))
    XCTAssertTrue(config.contains("  User admin"))
    XCTAssertTrue(config.contains("  ProxyCommand exec /usr/bin/nc \"$('/opt/homebrew/bin/tart' ip 'my-vm')\" %p"))
  }

  func testQuotesNamesThatCouldBreakTheShellCommand() {
    let config = SSHConfig.render(entries: [("vm's", "admin")], tartPath: "/usr/local/bin/tart")

    XCTAssertTrue(config.contains("ip 'vm'\\''s'"))
  }

  func testSanitizesNamesThatAreNotValidHostAliases() {
    let config = SSHConfig.render(entries: [("my vm", "admin")], tartPath: "/usr/local/bin/tart")

    XCTAssertTrue(config.contains("Host tart-my-vm"))
    XCTAssertTrue(config.contains("ip 'my vm'"))
  }

  func testNoEntriesProducesOnlyHeader() {
    let config = SSHConfig.render(entries: [], tartPath: "/usr/local/bin/tart")

    XCTAssertFalse(config.contains("Host "))
    XCTAssertFalse(config.contains("ProxyCommand"))
  }
}
