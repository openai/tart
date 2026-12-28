import XCTest
@testable import tart

import Cirruslabs_TartGuestAgent_Apple_Swift
import Cirruslabs_TartGuestAgent_Grpc_Swift
import GRPC
import Network
import NIOPosix

final class AgentResolverTests: XCTestCase {
  func testWaitsForAgentToGetIPAddress() async throws {
    // This is how the agent replies when the VM doesn't have an IP address yet
    let agent = FakeAgent(failures: 1, status: GRPCStatus(code: .unknown, message: "cannot resolve VM's IP address"))

    let ip = try await withAgent(agent) { try await resolveAgentIP($0, secondsToWait: 10) }

    XCTAssertEqual(ip, IPv4Address("192.168.64.2"))
  }

  func testNoIPAddressWithoutWaiting() async throws {
    let agent = FakeAgent(failures: 1, status: GRPCStatus(code: .unknown, message: "cannot resolve VM's IP address"))

    let ip = try await withAgent(agent) { try await resolveAgentIP($0, secondsToWait: 0) }

    XCTAssertNil(ip)
  }

  func testUnsupportedAgentIsReported() async throws {
    let agent = FakeAgent(failures: 1, status: GRPCStatus(code: .unimplemented, message: nil))

    do {
      _ = try await withAgent(agent) { try await resolveAgentIP($0, secondsToWait: 10) }
      XCTFail("expected an error")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .unimplemented)
    }
  }

  private func resolveAgentIP(_ controlSocketURL: URL, secondsToWait: UInt16) async throws -> IPv4Address? {
    try await IP.resolveIP(MACAddress(fromString: "00:11:22:33:44:55")!, resolutionStrategy: .agent,
                           secondsToWait: secondsToWait, controlSocketURL: controlSocketURL)
  }

  private func withAgent<T>(_ agent: FakeAgent, _ body: (URL) async throws -> T) async throws -> T {
    let socketURL = URL(fileURLWithPath: "/tmp/tart-agent-\(UUID().uuidString).sock")

    let server = try await Server.insecure(group: MultiThreadedEventLoopGroup.singleton)
      .withServiceProviders([agent])
      .bind(unixDomainSocketPath: socketURL.path)
      .get()

    do {
      let result = try await body(socketURL)
      try await server.close().get()
      return result
    } catch {
      try? await server.close().get()
      throw error
    }
  }
}

private actor FakeAgent: AgentAsyncProvider {
  private var failures: Int
  private let status: GRPCStatus

  init(failures: Int, status: GRPCStatus) {
    self.failures = failures
    self.status = status
  }

  func resolveIP(request: ResolveIPRequest, context: GRPCAsyncServerCallContext) async throws -> ResolveIPResponse {
    if failures > 0 {
      failures -= 1
      throw status
    }

    return .with { $0.ip = "192.168.64.2" }
  }

  func exec(
    requestStream: GRPCAsyncRequestStream<ExecRequest>,
    responseStream: GRPCAsyncResponseStreamWriter<ExecResponse>,
    context: GRPCAsyncServerCallContext
  ) async throws {
    throw GRPCStatus(code: .unimplemented, message: nil)
  }
}
