#if canImport(WebKit)
import Foundation
import Network
import Testing
import WebKit
@testable import ArdiaWeb

@Suite(.serialized, .timeLimit(.minutes(1))) struct DownloadResumeTests {
  @Test func `retry asks only for the rest and fills the same file and row`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    #expect(try Data(contentsOf: stage.file).count == FileSite.size / 2)
    stage.view = nil
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, "bytes=\(FileSite.size / 2)-"])
    #expect(try stage.result() == [FileSite.body(1)])
    #expect(stage.center.items.map(\.id) == [broken.id])
    #expect(stage.center.items.first?.phase == .finished(stage.file))
    #expect(!stage.center.retry(broken.id))
  }

  @Test(arguments: FileSite.Change.allCases)
  func `a file that cannot be continued is loaded again in full`(change: FileSite.Change) async throws {
    let stage = try await DownloadStage()
    if change == .noValidator { stage.site.change = change }
    let broken = try await stage.breakOff()
    stage.site.change = change
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(try stage.result() == [FileSite.body(change.version)])
    #expect(stage.center.items.map(\.id) == [broken.id])
    #expect(stage.center.items.first?.phase == .finished(stage.file))
  }

  @Test func `a download that breaks again after it was continued starts over`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    stage.site.cuts = 1
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.center.items.first?.phase == .failed(.network))
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, "bytes=\(FileSite.size / 2)-", nil])
    #expect(try stage.result() == [FileSite.body(1)])
  }

  @Test(arguments: [nil, Data(count: 5)])
  func `a part that was deleted or changed is not continued`(left: Data?) async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    try FileManager.default.removeItem(at: stage.file)
    try left?.write(to: stage.file)
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, nil])
    #expect(try Set(stage.result()) == Set([FileSite.body(1), left].compactMap(\.self)))
  }

  @Test func `removing a broken row spares a newer file that took its name`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    try FileManager.default.removeItem(at: stage.file)
    await stage.start()
    await stage.settle()
    #expect(stage.center.items.last?.phase == .finished(stage.file))
    stage.center.forget([broken.id])
    #expect(try stage.result() == [FileSite.body(1)])
  }

  @Test func `removing the row or cancelling leaves no part of the file`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    stage.center.forget([broken.id])
    #expect(try stage.result().isEmpty)
    #expect(!stage.center.retry(broken.id))
    let next = try await stage.breakOff()
    stage.site.holds = true
    #expect(stage.center.retry(next.id))
    stage.center.forget([next.id])
    await stage.until { stage.site.ranges.count == 3 }
    stage.center.cancel(next.id)
    #expect(stage.center.items.last?.phase == .failed(.cancelled))
    #expect(try stage.result().isEmpty)
  }

  @Test func `a private download keeps nothing once it breaks off`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff(isPrivate: true)
    #expect(broken.source == nil)
    #expect(try stage.result().isEmpty)
    #expect(!stage.center.retry(broken.id))
  }

  @Test func `removing a finished row keeps its file`() async throws {
    let stage = try await DownloadStage()
    stage.site.cuts = 0
    await stage.start()
    await stage.settle()
    stage.center.forget(stage.center.items.map(\.id))
    #expect(try stage.result() == [FileSite.body(1)])
  }
}

private final class DownloadStage {
  let site: FileSite
  let center: DownloadCenter
  let folder = FileManager.default.temporaryDirectory.appending(path: "ardia-resume-\(UUID().uuidString)", directoryHint: .isDirectory)
  var view: WKWebView?

  init() async throws {
    site = try await FileSite()
    center = DownloadCenter(directory: folder)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    view = WKWebView(frame: .zero, configuration: configuration)
  }

  isolated deinit { try? FileManager.default.removeItem(at: folder) }

  var file: URL { folder.appending(path: "file.bin") }

  func result() throws -> [Data] {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { try Data(contentsOf: $0) }
  }

  func start(isPrivate: Bool = false) async {
    guard let download = await view?.startDownload(using: URLRequest(url: site.address)) else { return }
    center.track(download, isPrivate: isPrivate)
  }

  func breakOff(isPrivate: Bool = false) async throws -> DownloadCenter.Item {
    site.cuts = 1
    await start(isPrivate: isPrivate)
    await settle()
    let item = try #require(center.items.last)
    try #require(item.phase == .failed(.network))
    return item
  }

  func settle() async { await until { center.running.isEmpty } }

  func until(_ met: () -> Bool) async {
    while !met(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
  }
}

final class FileSite {
  enum Change: CaseIterable {
    case noRange
    case noValidator
    case newFile
    case newSize
    case newSizeIgnoringCondition

    var version: Int {
      switch self {
      case .noRange, .noValidator: 1
      case .newFile: 2
      case .newSize, .newSizeIgnoringCondition: 3
      }
    }
  }

  static let size = 1 << 20
  var change: Change?
  var cuts = 0
  var holds = false
  private(set) var ranges: [String?] = []
  private let listener: NWListener
  private var held: [NWConnection] = []

  static func body(_ version: Int) -> Data {
    var state = UInt64(version)
    return Data((0..<size + version / 3 * 4096).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return UInt8(truncatingIfNeeded: state >> 56)
    })
  }

  init() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    listener = try NWListener(using: parameters)
    let (ready, signal) = AsyncStream.makeStream(of: Void.self)
    listener.stateUpdateHandler = { if case .ready = $0 { signal.finish() } }
    listener.newConnectionHandler = { [weak self] connection in
      MainActor.assumeIsolated {
        connection.start(queue: .main)
        self?.read(connection)
      }
    }
    listener.start(queue: .main)
    for await _ in ready {}
  }

  isolated deinit { listener.cancel() }

  var address: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file")! }

  private func read(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        guard let self, let data, !data.isEmpty else { return connection.cancel() }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        func header(_ name: String) -> String? {
          lines.first { $0.lowercased().hasPrefix(name + ": ") }.map { String($0.dropFirst(name.count + 2)) }
        }
        self.ranges.append(header("range"))
        if self.holds { self.held.append(connection) } else { self.answer(connection, range: header("range"), condition: header("if-range")) }
      }
    }
  }

  private func answer(_ connection: NWConnection, range: String?, condition: String?) {
    let version = change?.version ?? 1
    let tag = "\"v\(version)\""
    let isCurrent = condition == nil || condition == tag || change == .newSizeIgnoringCondition
    let honoured = change != .noRange && change != .noValidator && isCurrent
    let start = honoured ? range.flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0 : 0
    let body = Self.body(version)
    let rest = body[start...]
    var head = start > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n" : "HTTP/1.1 200 OK\r\n"
    head += "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=file.bin\r\nContent-Length: \(rest.count)\r\n"
    if change != .noValidator { head += "ETag: \(tag)\r\n" }
    if change != .noRange && change != .noValidator { head += "Accept-Ranges: bytes\r\n" }
    let isCut = cuts > 0
    cuts = max(cuts - 1, 0)
    connection.send(content: Data((head + "Connection: close\r\n\r\n").utf8) + rest.prefix(isCut ? rest.count / 2 : rest.count), completion: .contentProcessed { _ in
      connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    })
    held.append(connection)
  }
}
#endif
