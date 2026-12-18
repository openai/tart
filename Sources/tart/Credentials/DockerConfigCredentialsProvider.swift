import Foundation

class DockerConfigCredentialsProvider: CredentialsProvider {
  let userFriendlyName = "Docker configuration credentials provider"

  func retrieve(host: String) throws -> (String, String)? {
    let dockerConfigURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker").appendingPathComponent("config.json")
    if !FileManager.default.fileExists(atPath: dockerConfigURL.path) {
      return nil
    }
    let config = try JSONDecoder().decode(DockerConfig.self, from: Data(contentsOf: dockerConfigURL))

    if let credentialsFromAuth = config.findAuth(host: host)?.decodeCredentials() {
      return credentialsFromAuth
    }
    if let helperProgram = try config.findCredHelper(host: host) {
      return try executeHelper(binaryName: "docker-credential-\(helperProgram)", host: host)
    }

    return nil
  }

  func executeHelper(binaryName: String, host: String) throws -> (String, String)? {
    guard let executableURL = resolveBinaryPath(binaryName) else {
      throw CredentialsProviderError.Failed(message: "\(binaryName) not found in PATH")
    }

    let process = Process.init()
    process.executableURL = executableURL
    process.arguments = ["get"]

    let outPipe = Pipe()
    let inPipe = Pipe()

    process.standardOutput = outPipe
    process.standardInput = inPipe

    process.launch()

    do {
      try inPipe.fileHandleForWriting.write(contentsOf: "\(host)\n".data(using: .utf8)!)
    } catch {
      throw CredentialsProviderError.Failed(message: "Failed to write host to Docker helper!")
    }
    inPipe.fileHandleForWriting.closeFile()

    let outputData = try outPipe.fileHandleForReading.readToEnd()

    process.waitUntilExit()

    if !(process.terminationReason == .exit && process.terminationStatus == 0) {
      // Credential helpers report a missing entry with this message[1],
      // which means there are no credentials rather than a failure
      //
      // [1]: https://github.com/docker/docker-credential-helpers/blob/master/credentials/error.go
      if let outputData = outputData,
         String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "credentials not found in native keychain" {
        return nil
      }

      if let outputData = outputData {
        print(String(decoding: outputData, as: UTF8.self))
      }
      throw CredentialsProviderError.Failed(message: "Docker helper failed!")
    }
    if outputData == nil || outputData?.count == 0 {
      throw CredentialsProviderError.Failed(message: "Docker helper output is empty!")
    }

    let getOutput = try JSONDecoder().decode(DockerGetOutput.self, from: outputData!)
    return (getOutput.Username, getOutput.Secret)
  }

  func store(host: String, user: String, password: String) throws {
    throw CredentialsProviderError.Failed(message: "Docker helpers don't support storing!")
  }
}

struct DockerConfig: Codable {
  var auths: Dictionary<String, DockerAuthConfig>? = Dictionary()
  var credHelpers: Dictionary<String, String>? = Dictionary()

  // Docker stores Docker Hub credentials under its index server address,
  // even when logging in with "docker login docker.io"
  static let dockerHubAuthKey = "https://index.docker.io/v1/"

  func findAuth(host: String) -> DockerAuthConfig? {
    guard let auths else {
      return nil
    }

    if let auth = auths[host] {
      return auth
    }

    // Docker also matches keys stored as URLs, like "https://ghcr.io",
    // by their host[1]
    //
    // [1]: https://github.com/docker/cli/blob/master/cli/config/credentials/file_store.go
    if let (_, auth) = auths.first(where: { Self.hostname(fromAuthKey: $0.key) == host }) {
      return auth
    }

    if host.lowercased() == "docker.io" {
      return auths[Self.dockerHubAuthKey]
    }

    return nil
  }

  static func hostname(fromAuthKey key: String) -> String {
    var hostname = Substring(key)
    if let schemeEnd = hostname.range(of: "://") {
      hostname = hostname[schemeEnd.upperBound...]
    }

    return String(hostname.prefix { $0 != "/" })
  }

  func findCredHelper(host: String) throws -> String? {
    // Tart supports wildcards in credHelpers
    // Similar to what is requested from Docker: https://github.com/docker/cli/issues/2928

    guard let credHelpers else {
      return nil
    }

    if let helperProgram = credHelpers[host] {
      return helperProgram
    }

    for (hostPattern, helperProgram) in credHelpers {
      let compiledPattern = try? Regex(hostPattern)
      if (try compiledPattern?.wholeMatch(in: host) != nil) {
        return helperProgram
      }
    }
    return nil
  }
}

struct DockerAuthConfig: Codable {
  var auth: String? = nil

  func decodeCredentials() -> (String, String)? {
    // auth is a base64("username:password")
    guard let authBase64 = auth else {
      return nil
    }
    guard let data = Data(base64Encoded: authBase64) else {
      return nil
    }
    guard let components = String(data: data, encoding: .utf8)?.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false) else {
      return nil
    }
    if components.count != 2 {
      return nil
    }
    return (String(components[0]), String(components[1]))
  }
}

struct DockerGetOutput: Codable {
  var Username: String
  var Secret: String
}
