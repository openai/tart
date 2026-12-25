import Foundation
import Algorithms
import Retry

enum RegistryError: Error {
  case UnexpectedHTTPStatusCode(when: String, code: Int, details: String = "")
  case MissingLocationHeader
  case AuthFailed(why: String, details: String = "")
  case MalformedHeader(why: String)
  case ManifestDigestMismatch(expected: String, actual: String)
  case BlobDigestMismatch(expected: String, actual: String)
}

enum HTTPMethod: String {
  case HEAD = "HEAD"
  case GET = "GET"
  case POST = "POST"
  case PUT = "PUT"
  case PATCH = "PATCH"
}

enum HTTPCode: Int {
  case Ok = 200
  case Created = 201
  case Accepted = 202
  case PartialContent = 206
  case Unauthorized = 401
  case NotFound = 404
}

extension Data {
  func asText() -> String {
    String(decoding: self, as: UTF8.self)
  }

  func asTextPreview(limit: Int = 1000) -> String {
    guard count > limit else {
      return asText()
    }

    return "\(asText().prefix(limit))..."
  }
}

extension AsyncThrowingStream<Data, Error> {
  func asData(limitBytes: Int64? = nil) async throws -> Data {
    var result = Data()

    for try await chunk in self {
      result += chunk

      if let limitBytes, result.count > limitBytes {
        return result
      }
    }

    return result
  }
}

struct TokenResponse: Decodable, Authentication {
  var token: String?
  var accessToken: String?
  var expiresIn: Int?
  var issuedAt: Date?

  static func parse(fromData: Data) throws -> Self {
    let decoder = Config.jsonDecoder()

    decoder.keyDecodingStrategy = .convertFromSnakeCase

    let dateFormatter = ISO8601DateFormatter()
    dateFormatter.formatOptions = [.withInternetDateTime]
    dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    let fractionalDateFormatter = ISO8601DateFormatter()
    fractionalDateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    fractionalDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)

    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let dateString = try container.decode(String.self)

      return dateFormatter.date(from: dateString) ?? fractionalDateFormatter.date(from: dateString) ?? Date()
    }

    var response = try decoder.decode(TokenResponse.self, from: fromData)
    response.issuedAt = response.issuedAt ?? Date()

    guard response.token != nil || response.accessToken != nil else {
      throw DecodingError.keyNotFound(CodingKeys.token, .init(codingPath: [], debugDescription: "Missing token or access_token. One must be present."))
    }

    return response
  }

  var tokenExpiresAt: Date {
    get {
      // Tokens can expire and expire_in field is used to determine when:
      //
      // >The duration in seconds since the token was issued that it will remain valid.
      // >When omitted, this defaults to 60 seconds. For compatibility with older clients,
      // >a token should never be returned with less than 60 seconds to live.
      //
      // [1]: https://docs.docker.com/registry/spec/auth/token/#requesting-a-token

      (issuedAt ?? Date()) + TimeInterval(expiresIn ?? 60)
    }
  }

  func header() -> (String, String) {
    return ("Authorization", "Bearer \(token ?? accessToken ?? "")")
  }

  func isValid() -> Bool {
    Date() < tokenExpiresAt
  }
}

class Registry {
  // Temporary errors, the same request might succeed a bit later
  private static let transientStatusCodes = [408, 429, 500, 502, 503, 504]

  let baseURL: URL
  let namespace: String
  let credentialsProviders: [CredentialsProvider]
  let authenticationKeeper = AuthenticationKeeper()

  // Host with an optional port (e.g. "127.0.0.1:5000"), which is used for naming
  // and credentials lookup. For Docker Hub it stays "docker.io", while baseURL
  // points to registry-1.docker.io.
  let host: String?

  init(baseURL: URL,
       namespace: String,
       host: String? = nil,
       credentialsProviders: [CredentialsProvider] = [EnvironmentCredentialsProvider(), DockerConfigCredentialsProvider(), KeychainCredentialsProvider()]
  ) throws {
    self.baseURL = baseURL
    self.namespace = namespace
    self.host = host ?? Registry.hostWithPort(of: baseURL)
    self.credentialsProviders = credentialsProviders
  }

  convenience init(
    host: String,
    namespace: String,
    insecure: Bool = false,
    credentialsProviders: [CredentialsProvider] = [EnvironmentCredentialsProvider(), DockerConfigCredentialsProvider(), KeychainCredentialsProvider()]
  ) throws {
    let proto = insecure ? "http" : "https"
    // "https://ghcr.io" would still parse, as a URL with "https" as its host
    let lowercasedHost = host.lowercased()
    let hasScheme = lowercasedHost.hasPrefix("http://") || lowercasedHost.hasPrefix("https://")
    guard !hasScheme,
          var baseURLComponents = URLComponents(string: proto + "://" + host + "/v2/"),
          var baseURL = baseURLComponents.url else {
      var hint = ""

      if hasScheme {
        hint += ", make sure that it doesn't start with http:// or https://"
      }

      throw RuntimeError.ImproperlyFormattedHost(host, hint)
    }

    // Naming and credentials lookup use the host and port of the original URL,
    // so it's "docker.io" for Docker Hub and "127.0.0.1:5000" for "127.0.0.1:05000"
    let normalizedHost = Registry.hostWithPort(of: baseURL)

    // Docker Hub serves its registry API from registry-1.docker.io, while docker.io,
    // the host used in image names, redirects to Docker's website. URLSession follows
    // these redirects, so we'd get an HTML page with HTTP 200 instead of an API
    // response, which breaks pushing, pulling and "tart login" credentials validation.
    //
    // Host names are case insensitive, and only the host is replaced,
    // so an explicit port like in "Docker.IO:443" is kept.
    if baseURLComponents.host?.lowercased() == "docker.io" {
      baseURLComponents.host = "registry-1.docker.io"
      baseURL = baseURLComponents.url!
    }

    try self.init(baseURL: baseURL, namespace: namespace, host: normalizedHost, credentialsProviders: credentialsProviders)
  }

  private static func hostWithPort(of url: URL) -> String? {
    guard let host = url.host else { return nil }

    if let port = url.port {
      return "\(host):\(port)"
    }

    return host
  }

  func ping() async throws {
    let (_, response) = try await dataRequest(.GET, endpointURL("/v2/"))
    if response.statusCode != HTTPCode.Ok.rawValue {
      throw RegistryError.UnexpectedHTTPStatusCode(when: "doing ping", code: response.statusCode)
    }
  }

  func pushManifest(reference: String, manifest: OCIManifest) async throws -> String {
    let manifestJSON = try manifest.toJSON()

    try await retryTransientStatusCodes {
      let (data, response) = try await dataRequest(.PUT, endpointURL("\(namespace)/manifests/\(reference)"),
                                                   headers: ["Content-Type": manifest.mediaType],
                                                   body: manifestJSON)
      if response.statusCode != HTTPCode.Created.rawValue {
        throw RegistryError.UnexpectedHTTPStatusCode(when: "pushing manifest", code: response.statusCode,
                                                     details: data.asTextPreview())
      }
    }

    return Digest.hash(manifestJSON)
  }

  public func pullManifest(reference: String) async throws -> (OCIManifest, Data) {
    let data = try await retryTransientStatusCodes {
      let (data, response) = try await dataRequest(.GET, endpointURL("\(namespace)/manifests/\(reference)"),
                                                   headers: ["Accept": ociManifestMediaType])
      if response.statusCode != HTTPCode.Ok.rawValue {
        throw RegistryError.UnexpectedHTTPStatusCode(when: "pulling manifest", code: response.statusCode,
                                                     details: data.asTextPreview())
      }

      return data
    }

    // A manifest requested by digest must be the one that was asked for
    if reference.starts(with: "sha256:") {
      let actualDigest = Digest.hash(data)

      if actualDigest != reference {
        throw RegistryError.ManifestDigestMismatch(expected: reference, actual: actualDigest)
      }
    }

    let manifest = try OCIManifest(fromJSON: data)

    return (manifest, data)
  }

  private func uploadLocationFromResponse(_ response: HTTPURLResponse) throws -> URLComponents {
    guard let uploadLocationRaw = response.value(forHTTPHeaderField: "Location") else {
      throw RegistryError.MissingLocationHeader
    }

    guard let uploadLocation = URL(string: uploadLocationRaw) else {
      throw RegistryError.MalformedHeader(why: "Location header contains invalid URL: \"\(uploadLocationRaw)\"")
    }

    return URLComponents(url: uploadLocation.absolutize(baseURL), resolvingAgainstBaseURL: true)!
  }

  public func pushBlob(fromData: Data, chunkSizeMb: Int = 0, digest: String? = nil) async throws -> String {
    let digest = digest ?? Digest.hash(fromData)
    var firstAttempt = true

    return try await retryTransientStatusCodes {
      // The registry might have stored the blob even though it responded with an error
      if !firstAttempt, try await checkBlob(digest) {
        return digest
      }
      firstAttempt = false

      // We can't tell how much of a failed upload was stored, so always start a new one
      return try await uploadBlob(fromData: fromData, chunkSizeMb: chunkSizeMb, digest: digest)
    }
  }

  private func uploadBlob(fromData: Data, chunkSizeMb: Int, digest: String) async throws -> String {
    // Initiate a blob upload
    let (data, postResponse) = try await dataRequest(.POST, endpointURL("\(namespace)/blobs/uploads/"),
                                                     headers: ["Content-Length": "0"])
    if postResponse.statusCode != HTTPCode.Accepted.rawValue {
      throw RegistryError.UnexpectedHTTPStatusCode(when: "pushing blob (POST)", code: postResponse.statusCode,
                                                   details: data.asTextPreview())
    }

    // Figure out where to upload the blob
    var uploadLocation = try uploadLocationFromResponse(postResponse)

    if chunkSizeMb == 0 {
      // monolithic upload
      let (data, response) = try await dataRequest(
        .PUT,
        uploadLocation,
        headers: [
          "Content-Type": "application/octet-stream",
        ],
        parameters: ["digest": digest],
        body: fromData
      )
      if response.statusCode != HTTPCode.Created.rawValue {
        throw RegistryError.UnexpectedHTTPStatusCode(when: "pushing blob (PUT) to \(uploadLocation)",
                                                     code: response.statusCode, details: data.asTextPreview())
      }
      return digest
    }

    // chunked upload
    var uploadedBytes = 0
    let chunks = fromData.chunks(ofCount: chunkSizeMb == 0 ? fromData.count : chunkSizeMb * 1_000_000)
    for (index, chunk) in chunks.enumerated() {
      let lastChunk = index == (chunks.count - 1)
      let (data, response) = try await dataRequest(
        lastChunk ? .PUT : .PATCH, 
        uploadLocation,
        headers: [
          "Content-Type": "application/octet-stream",
          "Content-Range": "\(uploadedBytes)-\(uploadedBytes + chunk.count - 1)",
        ],
        parameters: lastChunk ? ["digest": digest] : [:],
        body: chunk
      )
      // always accept both statuses since AWS ECR is not following specification
      if response.statusCode != HTTPCode.Created.rawValue && response.statusCode != HTTPCode.Accepted.rawValue {
        throw RegistryError.UnexpectedHTTPStatusCode(when: "streaming blob to \(uploadLocation)",
                                                     code: response.statusCode, details: data.asTextPreview())
      }
      uploadedBytes += chunk.count
      // Update location for the next chunk
      uploadLocation = try uploadLocationFromResponse(response)
    }

    return digest
  }

  public func blobExists(_ digest: String) async throws -> Bool {
    try await retryTransientStatusCodes {
      try await checkBlob(digest)
    }
  }

  private func checkBlob(_ digest: String) async throws -> Bool {
    let (data, response) = try await dataRequest(.HEAD, endpointURL("\(namespace)/blobs/\(digest)"))

    switch response.statusCode {
    case HTTPCode.Ok.rawValue:
      return true
    case HTTPCode.NotFound.rawValue:
      return false
    default:
      throw RegistryError.UnexpectedHTTPStatusCode(when: "checking blob", code: response.statusCode, details: data.asTextPreview())
    }
  }

  public func pullBlob(_ digest: String, rangeStart: Int64 = 0, digestAccumulator: Digest? = nil, handler: (Data) async throws -> Void) async throws {
    var expectedStatusCode = HTTPCode.Ok
    var headers: [String: String] = [:]

    // Send Range header and expect HTTP 206 in return
    //
    // However, do not send Range header at all when rangeStart is 0,
    // because it makes no sense and we might get HTTP 200 in return
    if rangeStart != 0 {
      expectedStatusCode = HTTPCode.PartialContent
      headers["Range"] = "bytes=\(rangeStart)-"
    }

    // Only the request is re-tried, the handler hasn't received any data at this point
    let channel = try await retryTransientStatusCodes {
      let (channel, response) = try await channelRequest(.GET, endpointURL("\(namespace)/blobs/\(digest)"), headers: headers, viaFile: true)
      if response.statusCode != expectedStatusCode.rawValue {
        let body = try await channel.asData(limitBytes: 4096).asTextPreview()
        throw RegistryError.UnexpectedHTTPStatusCode(when: "pulling blob", code: response.statusCode,
                                                     details: body)
      }

      return channel
    }

    // Range retries need the caller's accumulator with the previously consumed prefix.
    // Without one, only complete downloads can be verified.
    let pulledDigest = digestAccumulator ?? ((rangeStart == 0 && digest.starts(with: "sha256:")) ? Digest() : nil)

    for try await part in channel {
      try Task.checkCancellation()

      try await handler(part)

      pulledDigest?.update(part)
    }

    if let pulledDigest {
      let actualDigest = pulledDigest.finalize()

      if actualDigest != digest {
        throw RegistryError.BlobDigestMismatch(expected: digest, actual: actualDigest)
      }
    }
  }

  /// Re-tries the operation when the registry responds with a temporary error, such as HTTP 503.
  ///
  /// Connection errors are left to the callers, see ``DiskV2`` and ``VMStorageOCI``.
  private func retryTransientStatusCodes<T>(_ operation: () async throws -> T) async throws -> T {
    try await retry(maxAttempts: 5, operation: operation) { error in
      guard case RegistryError.UnexpectedHTTPStatusCode(_, let code, _) = error,
            Self.transientStatusCodes.contains(code) else {
        return .throw
      }

      print("Error: registry responded with HTTP \(code), attempting to re-try...")

      return .retry
    }
  }

  private func endpointURL(_ endpoint: String) -> URLComponents {
    let url = URL(string: endpoint, relativeTo: baseURL)!

    return URLComponents(url: url, resolvingAgainstBaseURL: true)!
  }

  private func dataRequest(
    _ method: HTTPMethod,
    _ urlComponents: URLComponents,
    headers: Dictionary<String, String> = Dictionary(),
    parameters: Dictionary<String, String> = Dictionary(),
    body: Data? = nil,
    doAuth: Bool = true
  ) async throws -> (Data, HTTPURLResponse) {
    let (channel, response) = try await channelRequest(method, urlComponents,
                                                       headers: headers, parameters: parameters, body: body, doAuth: doAuth)

    return (try await channel.asData(), response)
  }

  private func channelRequest(
    _ method: HTTPMethod,
    _ urlComponents: URLComponents,
    headers: Dictionary<String, String> = Dictionary(),
    parameters: Dictionary<String, String> = Dictionary(),
    body: Data? = nil,
    doAuth: Bool = true,
    viaFile: Bool = false
  ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
    var urlComponents = urlComponents

    Self.updateQueryItems(parameters.map { key, value in
      URLQueryItem(name: key, value: value)
    }, in: &urlComponents)

    var request = URLRequest(url: urlComponents.url!)
    request.httpMethod = method.rawValue
    for (key, value) in headers {
      request.addValue(value, forHTTPHeaderField: key)
    }
    if let body = body {
      request.addValue("\(body.count)", forHTTPHeaderField: "Content-Length")
      request.httpBody = body
    }

    var (channel, response) = try await authAwareRequest(request: request, viaFile: viaFile, doAuth: doAuth)

    if doAuth && response.statusCode == HTTPCode.Unauthorized.rawValue {
      try await auth(response: response)
      (channel, response) = try await authAwareRequest(request: request, viaFile: viaFile, doAuth: doAuth)
    }

    return (channel, response)
  }

  // Preserve the exact encoding of existing query values, even when the
  // caller supplies no additional parameters. URLComponents.queryItems decodes
  // then re-encodes retained items, which changes values such as alpha%2Bbeta.
  private static func updateQueryItems(
    _ items: [URLQueryItem],
    in components: inout URLComponents,
    replacingExisting: Bool = false
  ) {
    guard !items.isEmpty else { return }

    var additions = URLComponents()
    additions.queryItems = items

    var existing = components.percentEncodedQueryItems ?? []
    if replacingExisting {
      let replacementNames = items.map { $0.name }
      existing.removeAll { item in
        guard let name = item.name.removingPercentEncoding else { return false }
        return replacementNames.contains(name)
      }
    }
    components.percentEncodedQueryItems = existing + (additions.percentEncodedQueryItems ?? [])
  }

  private func auth(response: HTTPURLResponse) async throws {
    // Process WWW-Authenticate header
    guard let wwwAuthenticateRaw = response.value(forHTTPHeaderField: "WWW-Authenticate") else {
      throw RegistryError.AuthFailed(why: "got HTTP 401, but WWW-Authenticate header is missing")
    }

    let wwwAuthenticate = try WWWAuthenticate(rawHeaderValue: wwwAuthenticateRaw)

    if wwwAuthenticate.scheme.lowercased() == "basic" {
      if let (user, password) = try lookupCredentials() {
        await authenticationKeeper.set(BasicAuthentication(user: user, password: password))
      }

      return
    }

    if wwwAuthenticate.scheme.lowercased() != "bearer" {
      throw RegistryError.AuthFailed(why: "WWW-Authenticate header's authentication scheme "
        + "\"\(wwwAuthenticate.scheme)\" is unsupported, expected \"Bearer\" scheme")
    }
    guard let realm = wwwAuthenticate.kvs["realm"] else {
      throw RegistryError.AuthFailed(why: "WWW-Authenticate header is missing a \"realm\" directive")
    }

    // Request a token
    guard var authenticateURL = URLComponents(string: realm) else {
      throw RegistryError.AuthFailed(why: "WWW-Authenticate header's realm directive "
        + "\"\(realm)\" doesn't look like URL")
    }

    // Token Authentication Specification[1]:
    //
    // >To respond to this challenge, the client will need to make a GET request
    // >[...] using the service and scope values from the WWW-Authenticate header.
    //
    // [1]: https://docs.docker.com/registry/spec/auth/token/
    let challengeQueryItems: [URLQueryItem] = ["scope", "service"].compactMap { key in
      if let value = wwwAuthenticate.kvs[key] {
        return URLQueryItem(name: key, value: value)
      } else {
        return nil
      }
    }

    Self.updateQueryItems(challengeQueryItems, in: &authenticateURL, replacingExisting: true)

    var headers: Dictionary<String, String> = Dictionary()

    if let (user, password) = try lookupCredentials() {
      let encodedCredentials = "\(user):\(password)".data(using: .utf8)?.base64EncodedString()
      headers["Authorization"] = "Basic \(encodedCredentials!)"
    }

    let (data, response) = try await dataRequest(.GET, authenticateURL, headers: headers, doAuth: false)
    if Self.transientStatusCodes.contains(response.statusCode) {
      throw RegistryError.UnexpectedHTTPStatusCode(when: "retrieving an authentication token",
                                                   code: response.statusCode, details: data.asTextPreview())
    }
    if response.statusCode != HTTPCode.Ok.rawValue {
      throw RegistryError.AuthFailed(why: "received unexpected HTTP status code \(response.statusCode) "
        + "while retrieving an authentication token", details: data.asTextPreview())
    }

    await authenticationKeeper.set(try TokenResponse.parse(fromData: data))
  }

  func lookupCredentials() throws -> (String, String)? {
    let host = self.host!

    for provider in credentialsProviders {
      do {
        if let (user, password) = try provider.retrieve(host: host) {
          return (user, password)
        }
      } catch (let e) {
        print("Failed to retrieve credentials using \(provider.userFriendlyName), authentication may fail: \(e)")
      }
    }
    return nil
  }

  private func authAwareRequest(request: URLRequest, viaFile: Bool = false, doAuth: Bool) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
    var request = request

    if doAuth {
      if let (name, value) = await authenticationKeeper.header() {
        request.addValue(value, forHTTPHeaderField: name)
      }
    }

    request.setValue("Tart/\(CI.version) (\(DeviceInfo.os); \(DeviceInfo.model))",
                     forHTTPHeaderField: "User-Agent")

    return try await Fetcher.fetch(request, viaFile: viaFile)
  }
}
