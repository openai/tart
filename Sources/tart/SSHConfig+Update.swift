import Foundation

extension SSHConfig {
  static func update() throws {
    let config = try Config()
    let entries = try VMStorageLocal().list().compactMap { name, vmDir -> (String, String)? in
      // Best-effort: a corrupt or unreadable config belonging to an
      // unrelated VM must not prevent starting this one.
      guard let user = (try? VMConfig(fromURL: vmDir.configURL))?.sshUser else {
        return nil
      }

      return (name, user)
    }

    let sshConfigURL = config.tartHomeDir.appendingPathComponent("ssh.config")
    let tartPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let contents = render(
      entries: entries,
      tartPath: tartPath,
      configPath: sshConfigURL.path,
      tartHome: ProcessInfo.processInfo.environment["TART_HOME"]
    )
    try contents.write(to: sshConfigURL, atomically: true, encoding: .utf8)
  }
}
