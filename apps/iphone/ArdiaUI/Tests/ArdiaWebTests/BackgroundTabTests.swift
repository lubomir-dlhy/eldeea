#if canImport(UIKit) && canImport(WebKit)
import ArdiaShell
import Foundation
import Network
import Testing
import WebKit
@testable import ArdiaWeb

@Suite(.serialized, .timeLimit(.minutes(1))) struct BackgroundTabTests {
  @Test func `a link opened in the background loads once and opening it does not load it again`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/page")
    #expect(stage.model.selectedTab?.id == "source")
    #expect(stage.session.liveTabID == "source")
    #expect(!tab.state.isLive)
    #expect(tab.webView?.bounds.size == Stage.size)
    await stage.until { tab.state.title == "page" && !tab.state.isLoading }
    stage.show(tab)
    #expect(!tab.isWaitingToBeShown)
    #expect(tab.webView?.isLoading == false)
    try await stage.settle(tab)
    #expect(stage.site.count(of: "/page") == 1)
  }

  @Test func `opening the tab while it still loads joins that load`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/held")
    await stage.until { stage.site.count(of: "/held") == 1 }
    stage.show(tab)
    stage.site.release()
    await stage.until { tab.state.title == "held" && !tab.state.isLoading }
    try await stage.settle(tab)
    #expect(stage.site.count(of: "/held") == 1)
  }

  @Test func `ten links keep the open page and load only a few`() async throws {
    let stage = try await Stage()
    let parked = (0..<5).map { stage.session.show(stage.core("parked\($0)")) }
    stage.session.show(stage.core("source"))
    let opened = try (0..<10).map { try stage.open("/page?\($0)", loads: $0 < WebSession.backgroundLimit) }
    #expect(opened.map { $0.webView != nil } == (0..<10).map { $0 < WebSession.backgroundLimit })
    #expect(stage.source.webView != nil)
    #expect(parked.map { $0.webView != nil } == [false, false, false, true, true])
    #expect(stage.model.tabs.tabs.suffix(10).map(\.id) == opened.map(\.id))
    stage.show(opened[9])
    await stage.until { opened[9].state.title == "page" }
    #expect(stage.site.count(of: "/page?9") == 1)
  }

  @Test func `saving data leaves the page for when the tab is opened`() async throws {
    let stage = try await Stage()
    stage.session.savesData = { true }
    let tab = try stage.open("/page", loads: false)
    #expect(tab.webView == nil)
    stage.show(tab)
    await stage.until { tab.state.title == "page" }
    #expect(stage.site.count(of: "/page") == 1)
  }

  @Test func `a memory warning leaves the tab able to load`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/held")
    await stage.until { stage.site.count(of: "/held") == 1 }
    stage.session.didReceiveMemoryWarning()
    #expect(tab.webView == nil)
    #expect(!tab.isWaitingToBeShown)
    stage.site.release()
    stage.show(tab)
    await stage.until { tab.state.title == "held" }
    #expect(tab.state.url?.path() == "/held")
  }

  @Test func `an alert waits for the tab to be opened`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/alert")
    await stage.until { !tab.state.requests.isEmpty }
    #expect(tab.state.request == nil)
    #expect(stage.source.state.request == nil)
    stage.show(tab)
    let request = try #require(tab.state.request)
    #expect(request.kind == .alert(message: "hello"))
    tab.state.finish(request, with: .accepted)
    await stage.until { tab.state.title == "answered" }
    #expect(stage.site.count(of: "/alert") == 1)
  }

  @Test func `a page waiting to be opened never becomes the media tab`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/media")
    await stage.until { tab.state.title == "media" && !tab.state.isLoading }
    try await stage.settle(tab)
    #expect(tab.state.media == nil)
    #expect(stage.session.mediaTab == nil)
    stage.show(tab)
    _ = try await tab.webView?.evaluateJavaScript("video.dispatchEvent(new Event('play'))")
    await stage.until { stage.session.mediaTab === tab }
  }

  @Test(arguments: ["/file", "/broken"])
  func `a download or a failed load starts over when the tab is opened`(path: String) async throws {
    let stage = try await Stage()
    let tab = try stage.open(path)
    await stage.until { tab.webView == nil }
    #expect(tab.state.requests.isEmpty)
    #expect(tab.state.failure == nil)
    let before = stage.site.count(of: path)
    stage.show(tab)
    await stage.until { tab.state.request != nil || tab.state.failure != nil }
    #expect(stage.site.count(of: path) > before)
  }

  @Test func `an Incognito link stays in the Incognito store`() async throws {
    let stage = try await Stage(isPrivate: true)
    let tab = try stage.open("/page")
    #expect(tab.isPrivate)
    #expect(tab.webView?.configuration.websiteDataStore === stage.source.webView?.configuration.websiteDataStore)
    #expect(tab.webView?.configuration.websiteDataStore.isPersistent == false)
  }
}

private final class Stage {
  static let size = CGSize(width: 390, height: 800)
  let site: LocalSite
  let session: WebSession
  let model: AppModel
  let source: WebTab

  init(isPrivate: Bool = false) async throws {
    site = try await LocalSite()
    let tabs = (["source"] + (0..<5).map { "parked\($0)" }).map {
      CoreTab(id: $0, url: "about:blank", title: "", isPrivate: isPrivate, lastActiveMs: 1)
    }
    model = AppModel(core: PreviewCoreServices(tabs: tabs, selectedId: "source"))
    session = WebSession(snapshots: TabSnapshotStore(directory: nil), sessions: SessionStateStore(directory: nil))
    session.savesData = { false }
    session.attach(model)
    source = session.show(tabs[0])
    source.webView?.frame.size = Self.size
  }

  func core(_ id: String) -> CoreTab { model.tabs.tabs.first { $0.id == id }! }

  func open(_ path: String, loads: Bool = true) throws -> WebTab {
    session.openInNewTab(site.address(path), from: source, background: true)
    let core = try #require(model.tabs.tabs.last)
    try #require((session.existingTab(core.id) != nil) == loads)
    return session.tab(for: core)
  }

  func show(_ tab: WebTab) {
    model.selectTab(id: tab.id)
    session.show(core(tab.id))
  }

  func settle(_ tab: WebTab) async throws {
    _ = try await tab.webView?.evaluateJavaScript("1")
  }

  func until(_ met: () -> Bool) async {
    while !met(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
  }
}

private final class LocalSite {
  private let listener: NWListener
  private var requests: [String] = []
  private var held: [NWConnection] = []
  private var holds = true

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

  func count(of path: String) -> Int { requests.count { $0 == path } }

  func release() {
    holds = false
    for connection in held { answer(connection, html: "<title>held</title>") }
    held.removeAll()
  }

  private func read(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
        guard let self, line.count > 1 else { return connection.cancel() }
        let path = String(line[1])
        self.requests.append(path)
        switch path {
        case "/held" where self.holds: self.held.append(connection)
        case "/broken": connection.cancel()
        case "/alert": self.answer(connection, html: "<title>asking</title><script>alert('hello');document.title='answered'</script>")
        case "/media":
          self.answer(connection, html: "<title>media</title><video id=video></video><script>onload = () => video.dispatchEvent(new Event('play'))</script>")
        case "/file": self.answer(connection, html: "x", header: "Content-Disposition: attachment; filename=a.zip\r\n")
        default: self.answer(connection, html: "<title>\(path == "/held" ? "held" : "page")</title>")
        }
      }
    }
  }

  private func answer(_ connection: NWConnection, html: String, header: String = "") {
    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\(header)Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data((head + html).utf8), completion: .contentProcessed { _ in connection.cancel() })
  }
}
#endif
