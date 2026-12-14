import ArgumentParser
import Foundation
import NIO
import NIOHTTP1

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(abstract: "Serve the local VM API over a Unix socket")

  @Option(help: "Absolute socket path in a private directory owned by you")
  var socket: String

  func validate() throws {
    var info = stat()
    let parent = (socket as NSString).deletingLastPathComponent
    guard socket.hasPrefix("/"), !socket.hasSuffix("/"), stat(parent, &info) == 0,
          info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
      throw ValidationError("Use an absolute socket path in a directory you own with mode 0700")
    }
  }

  func run() async throws {
    guard let executable = Bundle.main.executableURL else {
      throw ValidationError("Cannot locate the Tart executable")
    }
    let api = LocalAPI(executable: executable)
    let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .childChannelInitializer { channel in
        channel.pipeline.configureHTTPServerPipeline().flatMap {
          channel.pipeline.addHandler(LocalHTTPHandler(api: api))
        }
      }
      .bind(unixDomainSocketPath: socket).get()

    // Only clean up the socket we successfully bound.
    var bound = stat()
    let identified = lstat(socket, &bound) == 0
    defer {
      var current = stat()
      if identified, lstat(socket, &current) == 0, current.st_dev == bound.st_dev,
         current.st_ino == bound.st_ino {
        unlink(socket)
      }
    }
    try await withTaskCancellationHandler {
      try await server.closeFuture.get()
    } onCancel: {
      server.close(promise: nil)
    }
  }
}

private final class LocalHTTPHandler: ChannelInboundHandler {
  typealias InboundIn = HTTPServerRequestPart
  typealias OutboundOut = HTTPServerResponsePart

  let api: LocalAPI
  var head: HTTPRequestHead?
  var body = Data()
  var finished = false

  init(api: LocalAPI) {
    self.api = api
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !finished else { return }
    let channel = context.channel
    switch unwrapInboundIn(data) {
    case .head(let request):
      head = request
    case .body(let bytes):
      guard body.count + bytes.readableBytes <= 4096 else {
        finished = true
        Self.send((.payloadTooLarge, ["error": "body_too_large"]), to: channel)
        return
      }
      body.append(contentsOf: bytes.readableBytesView)
    case .end:
      guard let head else { return }
      finished = true
      Task { [api, body] in
        Self.send(await api.handle(head.method, head.uri, body), to: channel)
      }
    }
  }

  static func send(_ response: LocalAPI.Response, to channel: Channel) {
    var (status, json) = response
    let data: Data
    do {
      data = try JSONSerialization.data(withJSONObject: json)
    } catch {
      status = .internalServerError
      data = Data(#"{"error":"encoding_failed"}"#.utf8)
    }
    let headers: HTTPHeaders = ["content-type": "application/json", "content-length": String(data.count), "connection": "close"]
    let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
    channel.write(HTTPServerResponsePart.head(head), promise: nil)
    channel.write(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data))), promise: nil)
    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
      channel.close(promise: nil)
    }
  }
}
