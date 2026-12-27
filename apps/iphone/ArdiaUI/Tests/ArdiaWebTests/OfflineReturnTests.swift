#if canImport(UIKit) && canImport(WebKit)
import ArdiaDesign
import ArdiaShell
import Foundation
import Network
import Testing
import UIKit
import WebKit
@testable import ArdiaWeb

@Suite(.serialized, .timeLimit(.minutes(1))) struct OfflineReturnTests {
  @Test(arguments: [false, true])
  func `a page that failed offline loads once when the connection returns`(isPrivate: Bool) async throws {
    let stage = try await OfflineStage(isPrivate: isPrivate)
    let tab = await stage.fail("a")
    await stage.reconnect()
    #expect(tab.state.isRetrying)
    await stage.until { tab.state.title == "page" && !tab.state.isLoading }
    #expect(tab.state.failure == nil)
    await stage.reconnect()
    #expect(!tab.state.isLoading)
    #expect(stage.site.requests == ["GET /a"])
  }

  @Test func `a dead server is asked once for each return`() async throws {
    let stage = try await OfflineStage()
    let tab = await stage.fail("a")
    stage.site.isUp = false
    for _ in 0..<2 {
      let loads = tab.state.loadGeneration
      await stage.reconnect()
      #expect(tab.state.isRetrying)
      await stage.until { tab.state.failure != nil && !tab.state.isRetrying && !tab.state.isLoading && tab.state.loadGeneration == loads + 1 }
      await stage.report(true)
      stage.session.show(stage.core("a"))
      NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      #expect(!tab.state.isRetrying)
      #expect(tab.state.loadGeneration == loads + 1)
    }
  }

  @Test func `a background tab waits until it is shown`() async throws {
    let stage = try await OfflineStage()
    let first = await stage.fail("a")
    let second = await stage.fail("b")
    await stage.reconnect()
    await stage.until { second.state.title == "page" }
    #expect(stage.site.requests == ["GET /b"])
    #expect(first.state.failure != nil)
    stage.select("a")
    await stage.until { first.state.title == "page" }
    #expect(stage.site.requests.last == "GET /a")
    #expect(stage.site.requests.count == 2)
  }

  @Test func `nothing moves while an address is typed`() async throws {
    let stage = try await OfflineStage()
    let tab = await stage.fail("a")
    stage.model.send(.openSearch(SearchSession(anchor: nil)))
    await stage.reconnect()
    #expect(!tab.state.isRetrying)
    stage.model.send(.closeSearch)
    stage.session.retryIfBackOnline()
    await stage.until { tab.state.title == "page" }
    #expect(stage.site.requests == ["GET /a"])
  }

  @Test func `a return while the app is in the background waits for the app`() async throws {
    let stage = try await OfflineStage()
    let tab = await stage.fail("a")
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    await stage.reconnect()
    #expect(!tab.state.isRetrying)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    await stage.until { tab.state.title == "page" }
    #expect(stage.site.requests == ["GET /a"])
  }

  @Test func `a try the person already started is left alone`() async throws {
    let stage = try await OfflineStage()
    let tab = await stage.fail("a")
    stage.site.isHolding = true
    tab.reload()
    await stage.until { stage.site.requests.count == 1 }
    await stage.reconnect()
    #expect(stage.site.requests.count == 1)
    stage.site.release()
    await stage.until { tab.state.title == "page" && !tab.state.isLoading }
    #expect(stage.site.requests.count == 1)
  }

  @Test func `a load that breaks after the connection already returned is tried again`() async throws {
    let stage = try await OfflineStage()
    stage.site.isHolding = true
    let tab = stage.select("a")
    await stage.until { stage.site.requests.count == 1 }
    await stage.reconnect()
    stage.site.isUp = false
    stage.site.dropHeld()
    await stage.until { tab.state.loadGeneration == 2 && tab.state.failure != nil && !tab.state.isLoading }
    #expect(!tab.state.isRetrying)
  }

  @Test func `a form that was sent is never sent or opened again`() async throws {
    let stage = try await OfflineStage()
    let tab = stage.select("a")
    await stage.until { tab.state.title == "page" && !tab.state.isLoading }
    stage.site.isUp = false
    _ = try await tab.webView?.evaluateJavaScript("document.forms[0].submit()")
    await stage.until { tab.state.failure != nil }
    let sent = stage.site.requests
    #expect(sent.contains("POST /send"))
    stage.site.isUp = true
    await stage.reconnect()
    #expect(!tab.state.isRetrying)
    #expect(tab.state.failure?.retriesWhenOnline == true)
    #expect(stage.site.requests == sent)
  }
}

private final class OfflineStage {
  let site: FlakySite
  let session: WebSession
  let model: AppModel
  private let report: AsyncStream<Bool>.Continuation

  init(isPrivate: Bool = false) async throws {
    let site = try await FlakySite()
    self.site = site
    let tabs = ["a", "b"].map { CoreTab(id: $0, url: site.address("/\($0)").absoluteString, title: "", isPrivate: isPrivate, lastActiveMs: 1) }
    let (reports, report) = AsyncStream.makeStream(of: Bool.self)
    self.report = report
    model = AppModel(core: PreviewCoreServices(tabs: tabs, selectedId: "a"))
    session = WebSession(snapshots: TabSnapshotStore(directory: nil), sessions: SessionStateStore(directory: nil), connection: { reports })
    session.attach(model)
  }

  func core(_ id: String) -> CoreTab { model.tabs.tabs.first { $0.id == id }! }

  @discardableResult
  func select(_ id: String) -> WebTab {
    model.selectTab(id: id)
    return session.show(core(id))
  }

  func fail(_ id: String) async -> WebTab {
    site.isUp = false
    let tab = select(id)
    await until { tab.state.failure != nil && !tab.state.isLoading }
    site.isUp = true
    site.requests.removeAll()
    return tab
  }

  func report(_ online: Bool) async {
    report.yield(online)
    for _ in 0..<20 { await Task.yield() }
  }

  func reconnect() async {
    let before = session.connectionReturns
    report.yield(false)
    report.yield(true)
    await until { session.connectionReturns == before + 1 }
  }

  func until(_ met: () -> Bool) async {
    while !met(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
  }
}

private final class FlakySite {
  var isUp = true
  var isHolding = false
  var requests: [String] = []
  private let listener: NWListener
  private var held: [NWConnection] = []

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

  func address(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }

  func release() {
    isHolding = false
    held.forEach(answer)
    held.removeAll()
  }

  func dropHeld() {
    isHolding = false
    held.forEach { $0.cancel() }
    held.removeAll()
  }

  private func read(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
        guard let self, line.count > 1 else { return connection.cancel() }
        self.requests.append("\(line[0]) \(line[1])")
        if self.isHolding { self.held.append(connection) } else if self.isUp { self.answer(connection) } else { connection.cancel() }
      }
    }
  }

  private func answer(_ connection: NWConnection) {
    let html = "<title>page</title><form method=post action=/send><input name=a value=1></form>"
    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data((head + html).utf8), completion: .contentProcessed { _ in connection.cancel() })
  }
}
#endif
