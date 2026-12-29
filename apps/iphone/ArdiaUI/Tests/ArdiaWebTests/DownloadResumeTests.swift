#if canImport(WebKit)
import Foundation
import Network
import Testing
import WebKit
@testable import ArdiaWeb

@Suite(.serialized, .timeLimit(.minutes(1))) struct DownloadResumeTests {
  static let half = "bytes=\(FileSite.size / 2)-"
  static let own = Data("a file of my own".utf8)

  @Test func `retry asks only for the rest and fills the same row`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    #expect(stage.result().isEmpty)
    stage.view = nil
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, Self.half])
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
    #expect(stage.center.items.map(\.id) == [broken.id])
    #expect(stage.center.items.first?.phase == .finished(stage.file))
    #expect(stage.center.retry(broken.id))
    #expect(stage.site.ranges.count == 2)
    #expect(stage.parts.isEmpty)
  }

  @Test(arguments: FileSite.Change.allCases)
  func `a file that cannot be continued is loaded again in full`(change: FileSite.Change) async throws {
    let stage = try await DownloadStage()
    if change == .noValidator { stage.site.change = change }
    let broken = try await stage.breakOff()
    stage.site.change = change
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.result() == ["file.bin": FileSite.body(change.version)])
    #expect(stage.center.items.map(\.id) == [broken.id])
    #expect(stage.center.items.first?.phase == .finished(stage.file))
    #expect(stage.parts.isEmpty)
    let isOneRequest = change == .newFile || change == .noRange
    #expect(stage.site.ranges.count == (isOneRequest || change == .noValidator ? 2 : 3))
  }

  @Test(arguments: FileSite.Validator.allCases)
  func `only a strong tag or a date lets a download continue`(validator: FileSite.Validator) async throws {
    let stage = try await DownloadStage()
    stage.site.validator = validator
    let broken = try await stage.breakOff()
    #expect(stage.parts.count == (validator == .weak ? 0 : 1))
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, validator == .weak ? nil : Self.half])
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test func `a new file of another size is noticed before all of it was sent`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    stage.site.change = .newSize
    stage.site.stalls = true
    #expect(stage.center.retry(broken.id))
    await stage.until { stage.site.ranges.count == 3 }
    #expect(stage.site.ranges == [nil, Self.half, nil])
    #expect(stage.center.items.map(\.phase) == [.running])
  }

  @Test(arguments: [true, false])
  func `empty resume data or a missing part means a full load`(isEmpty: Bool) async throws {
    let stage = try await DownloadStage()
    stage.site.stalls = isEmpty
    if isEmpty {
      await stage.start()
      await stage.until { stage.parts.count == 1 }
      stage.center.download(try #require(stage.download), didFailWithError: URLError(.networkConnectionLost), resumeData: Data())
    } else {
      _ = try await stage.breakOff()
      try FileManager.default.removeItem(at: stage.partsFolder)
    }
    #expect(stage.parts.isEmpty)
    stage.site.stalls = false
    #expect(stage.center.retry(stage.center.items[0].id))
    await stage.settle()
    #expect(stage.site.ranges == [nil, nil])
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test(arguments: [nil, 2, 20])
  func `a retry that breaks or finds no connection can still continue`(share: Int?) async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    stage.site.isDown = share == nil
    stage.site.cuts = share == nil ? 0 : 1
    stage.site.share = share ?? 2
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.center.items.first?.phase == .failed(.network))
    #expect(stage.parts.count == 1)
    stage.site.isDown = false
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges == [nil] + Array(repeating: Self.half, count: share == nil ? 1 : 2))
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test(arguments: FileSite.Refusal.allCases, [true, false])
  func `an error or a login page is not taken for the file`(refusal: FileSite.Refusal, canContinue: Bool) async throws {
    let stage = try await DownloadStage()
    if !canContinue { stage.site.change = .noValidator }
    let broken = try await stage.breakOff()
    stage.site.refusal = refusal
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.center.items.map(\.phase) == [.failed(.noFile)])
    #expect(stage.center.items.map(\.name) == ["file.bin"])
    #expect(stage.result().isEmpty)
    #expect(stage.parts.count == (canContinue ? 1 : 0))
    stage.site.refusal = nil
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.ranges.last == (canContinue ? Self.half : nil))
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test(arguments: [true, false])
  func `a web page that was asked for or is sent as a file can be loaded again`(isAttachment: Bool) async throws {
    let stage = try await DownloadStage()
    stage.site.isAttachment = isAttachment
    stage.site.type = isAttachment ? stage.site.type : "text/html"
    stage.site.change = .noValidator
    let broken = try await stage.breakOff()
    stage.site.type = "text/html"
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.result().values.map(\.self) == [FileSite.body(1)])
  }

  @Test(arguments: OwnFile.allCases)
  func `a file of the same name in Downloads is never touched`(moment: OwnFile) async throws {
    let stage = try await DownloadStage()
    if moment == .cancel {
      stage.site.stalls = true
      await stage.start()
      await stage.until { stage.parts.count == 1 }
      try stage.saveOwnFile()
      stage.center.cancel(stage.center.items[0].id)
    } else {
      let broken = try await stage.breakOff()
      try stage.saveOwnFile()
      if moment == .breakAgain { stage.site.cuts = 1 }
      if moment == .remove { stage.center.forget([broken.id]) } else { #expect(stage.center.retry(broken.id)) }
      await stage.settle()
    }
    #expect(stage.result() == (moment == .retry ? ["file.bin": Self.own, "file 2.bin": FileSite.body(1)] : ["file.bin": Self.own]))
    if moment == .retry { #expect(stage.center.items.first?.name == "file 2.bin") }
  }

  @Test func `two files of one name both arrive`() async throws {
    let stage = try await DownloadStage()
    stage.site.stalls = true
    await stage.start()
    await stage.start()
    await stage.until { stage.parts.count == 2 }
    #expect(stage.center.items.map(\.name) == ["file.bin", "file 2.bin"])
    stage.center.items.map(\.id).forEach(stage.center.cancel)
    stage.site.stalls = false
    stage.center.items.map(\.id).forEach { #expect(stage.center.retry($0)) }
    await stage.settle()
    #expect(stage.result() == ["file.bin": FileSite.body(1), "file 2.bin": FileSite.body(1)])
    #expect(Set(stage.center.items.map(\.name)) == ["file.bin", "file 2.bin"])
  }

  @Test func `cancel and two quick retries load the file once`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    #expect(stage.center.retry(broken.id))
    stage.center.cancel(broken.id)
    #expect(stage.center.retry(broken.id))
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    await stage.until { stage.site.open == 0 && stage.parts.isEmpty }
    #expect(stage.center.items.map(\.phase) == [.finished(stage.file)])
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test func `removing a broken row drops its part and a finished row keeps its file`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff()
    stage.center.forget([broken.id])
    #expect(stage.parts.isEmpty)
    #expect(!stage.center.retry(broken.id))
    await stage.start()
    await stage.settle()
    stage.center.forget(stage.center.items.map(\.id))
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test func `removing a running row still lets its file arrive`() async throws {
    let stage = try await DownloadStage()
    await stage.start()
    stage.center.forget(stage.center.items.map(\.id))
    await stage.settle()
    #expect(stage.result() == ["file.bin": FileSite.body(1)])
  }

  @Test func `a private download keeps nothing once it breaks off or private browsing ends`() async throws {
    let stage = try await DownloadStage()
    let broken = try await stage.breakOff(isPrivate: true)
    #expect(broken.source == nil)
    #expect(stage.parts.isEmpty)
    #expect(!stage.center.retry(broken.id))
    stage.site.stalls = true
    await stage.start(isPrivate: true)
    await stage.until { stage.parts.count == 1 }
    stage.center.forgetPrivate()
    await stage.until { stage.site.open == 0 }
    #expect(stage.parts.isEmpty)
  }

  @Test func `only the newest broken downloads keep their parts`() async throws {
    let stage = try await DownloadStage()
    for _ in 0...DownloadCenter.keptFailures { _ = try await stage.breakOff() }
    #expect(stage.center.items.count == DownloadCenter.keptFailures)
    #expect(stage.parts.count == DownloadCenter.keptFailures)
  }

  @Test func `continuing sends the cookies of the space it came from`() async throws {
    let stage = try await DownloadStage()
    let cookie = try #require(HTTPCookie(properties: [.name: "sid", .value: "42", .domain: "127.0.0.1", .path: "/"]))
    await stage.view?.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
    stage.view?.load(URLRequest(url: stage.site.address.deletingLastPathComponent().appending(path: "login")))
    await stage.until { stage.view?.isLoading == false }
    let broken = try await stage.breakOff()
    #expect(stage.center.retry(broken.id))
    await stage.settle()
    #expect(stage.site.cookies.last == "sid=42")
  }

  @Test func `parts left by an earlier launch are cleared`() async throws {
    let stage = try await DownloadStage()
    _ = try await stage.breakOff()
    try stage.saveOwnFile()
    _ = DownloadCenter(directory: stage.folder, parts: stage.partsFolder)
    #expect(stage.parts.isEmpty)
    #expect(stage.result() == ["file.bin": Self.own])
  }
}

enum OwnFile: CaseIterable {
  case cancel
  case remove
  case retry
  case breakAgain
}

private final class DownloadStage {
  let site: FileSite
  let center: DownloadCenter
  let folder = FileManager.default.temporaryDirectory.appending(path: "ardia-resume-\(UUID().uuidString)", directoryHint: .isDirectory)
  let partsFolder = URL.cachesDirectory.appending(path: "ardia-parts-\(UUID().uuidString)", directoryHint: .isDirectory)
  var view: WKWebView?
  var download: WKDownload?

  init() async throws {
    site = try await FileSite()
    center = DownloadCenter(directory: folder, parts: partsFolder)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    view = WKWebView(frame: .zero, configuration: configuration)
  }

  isolated deinit {
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.removeItem(at: partsFolder)
  }

  var file: URL { folder.appending(path: "file.bin") }
  var parts: [String] { (try? FileManager.default.contentsOfDirectory(atPath: partsFolder.path(percentEncoded: false))) ?? [] }

  func result() -> [String: Data] {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, (try? Data(contentsOf: $0)) ?? Data()) })
  }

  func saveOwnFile() throws { try DownloadResumeTests.own.write(to: file) }

  func start(isPrivate: Bool = false) async {
    guard let download = await view?.startDownload(using: URLRequest(url: site.address)) else { return }
    self.download = download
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

  enum Validator: CaseIterable {
    case strong
    case modified
    case weak

    func header(_ version: Int) -> (name: String, value: String) {
      switch self {
      case .strong: ("ETag", "\"v\(version)\"")
      case .modified: ("Last-Modified", "Mon, 0\(version) Jun 2026 00:00:00 GMT")
      case .weak: ("ETag", "W/\"v\(version)\"")
      }
    }
  }

  enum Refusal: String, CaseIterable {
    case forbidden = "403 Forbidden"
    case missing = "404 Not Found"
    case broken = "500 Internal Server Error"
    case loginPage = "200 OK"
    case loginRedirect = "302 Found"
  }

  static let size = 1 << 20
  var change: Change?
  var validator = Validator.strong
  var refusal: Refusal?
  var type = "application/octet-stream"
  var cuts = 0
  var share = 2
  var stalls = false
  var isAttachment = true
  var isDown = false
  private(set) var cookies: [String?] = []
  private(set) var ranges: [String?] = []
  private let listener: NWListener
  private var held: [ObjectIdentifier: NWConnection] = [:]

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

  var open: Int { held.count }
  var address: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file")! }

  private func read(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        guard let self, let data, !data.isEmpty else { return connection.cancel() }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        func header(_ name: String) -> String? {
          lines.first { $0.lowercased().hasPrefix(name + ": ") }.map { String($0.dropFirst(name.count + 2)) }
        }
        guard !self.isDown else { return connection.cancel() }
        if lines[0].contains("/login") { return self.send("200 OK", type: "text/html", to: connection) }
        self.ranges.append(header("range"))
        self.cookies.append(header("cookie"))
        if let refusal = self.refusal { return self.send(refusal.rawValue, type: refusal == .forbidden ? "application/xml" : "text/html", to: connection) }
        self.answer(connection, range: header("range"), condition: header("if-range"))
      }
    }
  }

  private func send(_ status: String, type: String, to connection: NWConnection) {
    let head = "HTTP/1.1 \(status)\r\nLocation: /login\r\nContent-Type: \(type)\r\nContent-Length: 5\r\nConnection: close\r\n\r\nSorry"
    connection.send(content: Data(head.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    hold(connection)
  }

  private func hold(_ connection: NWConnection) {
    held[ObjectIdentifier(connection)] = connection
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
      MainActor.assumeIsolated {
        connection.cancel()
        self?.held[ObjectIdentifier(connection)] = nil
      }
    }
  }

  private func answer(_ connection: NWConnection, range: String?, condition: String?) {
    let version = change?.version ?? 1
    let tag = validator.header(version)
    let isCurrent = condition == nil || condition == tag.value || change == .newSizeIgnoringCondition
    let honoured = change != .noRange && change != .noValidator && isCurrent
    let start = honoured ? range.flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0 : 0
    let body = Self.body(version)
    let rest = body[start...]
    var head = start > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n" : "HTTP/1.1 200 OK\r\n"
    head += "Content-Type: \(type)\r\nContent-Disposition: \(isAttachment ? "attachment" : "inline"); filename=file.bin\r\nContent-Length: \(rest.count)\r\n"
    if change != .noValidator { head += "\(tag.name): \(tag.value)\r\n" }
    if change != .noRange && change != .noValidator { head += "Accept-Ranges: bytes\r\n" }
    let isCut = cuts > 0 || stalls
    cuts = max(cuts - 1, 0)
    connection.send(content: Data((head + "Connection: close\r\n\r\n").utf8) + rest.prefix(isCut ? rest.count / share : rest.count), completion: .contentProcessed { [stalls] _ in
      if !stalls { connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) }
    })
    hold(connection)
  }
}
#endif
