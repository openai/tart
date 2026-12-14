import Foundation
import NIOHTTP1

actor LocalAPI {
  typealias Response = (HTTPResponseStatus, [String: Any])

  private let executable: URL
  private var running = [String: Process]()
  private var completed = [(id: String, success: Bool)]()

  init(executable: URL) {
    self.executable = executable
  }

  func handle(_ method: NIOHTTP1.HTTPMethod, _ uri: String, _ body: Data) -> Response {
    switch (method, uri) {
    case (.GET, "/v1/status"):
      return (.ok, ["version": CI.version, "processors": ProcessInfo.processInfo.activeProcessorCount,
                    "memoryBytes": ProcessInfo.processInfo.physicalMemory, "activeOperations": running.count])
    case (.GET, "/v1/vms"):
      do {
        let vms = try VMStorageLocal().list().compactMap { name, directory -> [String: Any]? in
          do {
            let config = try VMConfig(fromURL: directory.configURL)
            return ["name": name, "state": try directory.state().rawValue,
                    "cpuCount": config.cpuCount, "memoryBytes": config.memorySize]
          } catch {
            if error.isFileNotFound() { return nil }
            throw error
          }
        }
        return (.ok, ["vms": vms])
      } catch {
        return (.internalServerError, ["error": "inventory_failed"])
      }
    case (.POST, "/v1/operations"):
      guard let request = try? JSONDecoder().decode([String: String].self, from: body),
            let arguments = Self.arguments(request) else {
        return (.badRequest, ["error": "invalid_operation"])
      }
      return start(arguments)
    case (.GET, _) where uri.hasPrefix("/v1/operations/"):
      let id = String(uri.dropFirst("/v1/operations/".count))
      if running[id] != nil {
        return (.ok, ["id": id, "state": "running"])
      }
      if let result = completed.first(where: { $0.id == id }) {
        if result.success { return (.ok, ["id": id, "state": "succeeded"]) }
        return (.ok, ["id": id, "state": "failed", "error": "command_failed"])
      }
      return (.notFound, ["error": "unknown_operation"])
    default:
      return (.notFound, ["error": "unknown_endpoint"])
    }
  }

  static func arguments(_ request: [String: String]) -> [String]? {
    func local(_ name: String) -> Bool {
      !name.isEmpty && !name.hasPrefix("-") && !name.hasPrefix(".") &&
        !name.contains("/") && !name.contains("\0") && name.utf8.count <= 255
    }
    guard let action = request["action"], let name = request["name"], local(name) else { return nil }
    if action == "clone" {
      guard request.count == 3, let source = request["source"], local(source) else { return nil }
      return ["clone", source, name]
    }
    guard request.count == 2 else { return nil }
    switch action {
    case "create": return ["create", "--linux", name]
    case "run": return ["run", "--no-graphics", name]
    case "stop", "delete": return [action, name]
    default: return nil
    }
  }

  private func start(_ arguments: [String]) -> Response {
    // Keep capacity for stop even if long-lived runs occupy every regular slot.
    guard running.count < (arguments.first == "stop" ? 17 : 16) else {
      return (.tooManyRequests, ["error": "busy"])
    }
    let id = UUID().uuidString
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { [weak self] child in
      let success = child.terminationReason == .exit && child.terminationStatus == 0
      Task { await self?.finish(id, success: success) }
    }
    do {
      try process.run()
      running[id] = process
      return (.accepted, ["id": id, "state": "running"])
    } catch {
      return (.internalServerError, ["error": "launch_failed"])
    }
  }

  private func finish(_ id: String, success: Bool) {
    running.removeValue(forKey: id)
    completed.append((id, success))
    if completed.count > 128 { completed.removeFirst() }
  }
}
