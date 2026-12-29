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

  @Test(arguments: Strain.allCases)
  func `a strained phone leaves the page for when the tab is opened`(strain: Strain) async throws {
    let stage = try await Stage()
    switch strain {
    case .savesData: stage.session.savesData = { true }
    case .savesPower: stage.session.savesPower = { true }
    case .smallMemory: stage.session.memory = 4_000_000_000
    case .ranLow: stage.session.didReceiveMemoryWarning()
    case .frontLoading:
      stage.source.load(stage.site.address("/held"))
      await stage.until { stage.source.state.isLoading && stage.site.count(of: "/held") == 1 }
    }
    let tab = try stage.open("/page", loads: false)
    #expect(tab.webView == nil)
    stage.show(tab)
    await stage.until { tab.state.title == "page" }
    #expect(stage.site.count(of: "/page") == 1)
  }

  @Test func `loading ahead resumes once the person has left the app after a memory warning`() async throws {
    let stage = try await Stage()
    stage.session.didReceiveMemoryWarning()
    _ = try stage.open("/page?1", loads: false)
    stage.session.sceneDidEnterBackground()
    _ = try stage.open("/page?2")
  }

  @Test(arguments: ["/page", "/held"])
  func `a page whose process ends while waiting loads when the tab is opened`(path: String) async throws {
    let stage = try await Stage()
    let tab = try stage.open(path)
    await stage.until { stage.site.count(of: path) == 1 && (path == "/held" || !tab.state.isLoading) }
    try await stage.endProcess(of: tab)
    stage.site.release()
    #expect(tab.state.failure == nil)
    stage.show(tab)
    await stage.until { tab.state.title == String(path.dropFirst()) && !tab.state.isLoading }
    #expect(tab.state.failure == nil)
  }

  @Test func `a permission question ends with the process that asked it`() async throws {
    let stage = try await Stage()
    let (tab, frame) = try await stage.openSecurePage()
    var answer: WKPermissionDecision?
    Task { answer = await Permission.camera.ask(tab, frame) }
    try await stage.settle(tab)
    try await stage.endProcess(of: tab)
    await stage.until { answer != nil }
    #expect(answer == .deny)
    stage.show(tab)
    #expect(tab.state.requests.isEmpty)
  }

  @Test func `a question on the page in front outlives the process of a page behind it`() async throws {
    let stage = try await Stage()
    let (tab, frame) = try await stage.openSecurePage()
    stage.show(tab)
    let behind = try stage.open("/page", from: tab)
    await stage.until { behind.state.title == "page" && !behind.state.isLoading }
    let asking = Task { await Permission.camera.ask(tab, frame) }
    await stage.until { tab.state.request != nil }
    try await stage.endProcess(of: behind)
    try await stage.settle(tab)
    let request = try #require(tab.state.request)
    #expect(!request.isAnswered)
    tab.state.finish(request, with: .accepted)
    #expect(await asking.value == .grant)
  }

  @Test func `a page paused with the app while loading finishes that load`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/held")
    await stage.until { stage.site.count(of: "/held") == 1 }
    try await stage.pauseApp(with: tab) { stage.site.release() }
    await stage.until { tab.state.title == "held" && !tab.state.isLoading }
    stage.show(tab)
    try await stage.settle(tab)
    #expect(tab.state.failure == nil)
    #expect(stage.site.count(of: "/held") == 1)
  }

  @Test func `a waiting question is still there after the app was left`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/once")
    await stage.until { !tab.state.requests.isEmpty }
    try await stage.pauseApp(with: tab) {}
    stage.show(tab)
    let request = try #require(tab.state.request)
    tab.state.finish(request, with: .accepted)
    await stage.until { stage.session.downloads.items.first.map { $0.phase != .running } ?? false }
    guard case .finished = stage.session.downloads.items.first?.phase else { return #expect(Bool(false)) }
    #expect(stage.site.count(of: "/once") == 1)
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

  @Test func `a one-use download is fetched once and its question waits for the tab to be opened`() async throws {
    let stage = try await Stage()
    let tab = try stage.open("/once")
    await stage.until { !tab.state.requests.isEmpty }
    #expect(tab.state.request == nil)
    #expect(stage.source.state.request == nil)
    stage.show(tab)
    let request = try #require(tab.state.request)
    #expect(request.kind == .download(fileName: "a.zip", canView: true))
    tab.state.finish(request, with: .accepted)
    await stage.until { stage.session.downloads.items.first.map { $0.phase != .running } ?? false }
    guard case .finished(let file) = stage.session.downloads.items.first?.phase else { return #expect(Bool(false)) }
    #expect(try String(contentsOf: file, encoding: .utf8) == "x")
    #expect(stage.site.count(of: "/once") == 1)
  }

  @Test(arguments: Release.allCases)
  func `a waiting download lets go of its page when the tab loses it`(release: Release) async throws {
    let stage = try await Stage()
    let tab = try stage.open("/file")
    await stage.until { !tab.state.requests.isEmpty }
    let question = try #require(tab.state.requests.first)
    weak let page = tab.webView
    switch release {
    case .closed:
      stage.model.closeTab(id: tab.id)
      stage.session.sync(with: stage.model.tabs)
    case .evicted:
      for index in 0..<5 { stage.session.show(stage.core("parked\(index)")) }
      stage.session.show(stage.core("source"))
    case .moved: tab.moveToSpace("other")
    case .memoryWarning: stage.session.didReceiveMemoryWarning()
    }
    #expect(question.isAnswered)
    #expect(tab.webView == nil)
    #expect(tab.state.requests.isEmpty)
    #expect(!tab.isWaitingToBeShown)
    await stage.until { page == nil }
    #expect(page == nil)
    guard release != .closed else { return }
    stage.show(tab)
    await stage.until { tab.state.request != nil }
    #expect(stage.site.count(of: "/file") == 2)
  }

  @Test(arguments: ["/broken", "/moved"])
  func `a load that reached the server fails once and is not repeated`(path: String) async throws {
    let stage = try await Stage()
    let tab = try stage.open(path)
    await stage.until { tab.state.failure != nil || tab.webView == nil }
    #expect(tab.state.failure?.failingURL?.path() == "/broken")
    let before = stage.site.count(of: path)
    stage.show(tab)
    try await stage.settle(tab)
    #expect(tab.state.failure != nil)
    #expect(!tab.state.isLoading)
    #expect(stage.site.count(of: path) == before)
  }

  @Test func `a load that never reached the server is tried again when the tab is opened`() async throws {
    let stage = try await Stage()
    await stage.site.stop()
    let tab = try stage.open("/page")
    await stage.until { tab.state.failure != nil || tab.webView == nil }
    #expect(tab.webView == nil)
    #expect(tab.state.failure == nil)
    stage.show(tab)
    #expect(tab.webView != nil)
    await stage.until { tab.state.failure != nil }
  }

  @Test(arguments: Permission.allCases)
  func `a permission question waits for the tab to be opened`(permission: Permission) async throws {
    let stage = try await Stage()
    let (tab, frame) = try await stage.openSecurePage()
    let asking = Task { await permission.ask(tab, frame) }
    try await stage.settle(tab)
    #expect(tab.state.requests.isEmpty)
    stage.show(tab)
    var answer: WKPermissionDecision?
    Task { answer = await asking.value }
    await stage.until { tab.state.request != nil || answer != nil }
    #expect(answer == nil)
    let request = try #require(tab.state.request)
    #expect(request.kind == permission.kind)
    tab.state.finish(request, with: .accepted)
    #expect(await asking.value == .grant)
  }

  @Test(arguments: Permission.allCases)
  func `a permission question from a page that is gone is refused`(permission: Permission) async throws {
    let stage = try await Stage()
    let (tab, frame) = try await stage.openSecurePage()
    let asking = Task { await permission.ask(tab, frame) }
    try await stage.settle(tab)
    tab.webView?.load(URLRequest(url: stage.site.address("/page")))
    var answer: WKPermissionDecision?
    Task { answer = await asking.value }
    await stage.until { answer != nil }
    #expect(answer == .deny)
    #expect(tab.isWaitingToBeShown)
    stage.show(tab)
    #expect(tab.state.requests.isEmpty)
  }

  @Test func `only an opened page may hand its link to another app`() async throws {
    let stage = try await Stage()
    var asked = 0
    stage.session.opensAppLinks = {
      asked += 1
      return false
    }
    let tab = try stage.open("/link")
    try await stage.followLink(in: tab)
    #expect(asked == 0)
    stage.show(tab)
    tab.load(stage.site.address("/link"))
    try await stage.followLink(in: tab)
    #expect(asked == 1)
  }

  @Test func `a page waiting to be opened asks nothing of the saved logins`() async throws {
    let stage = try await Stage()
    let vault = CountingVault()
    stage.session.loginVault = vault
    let (tab, _) = try await stage.openSecurePage()
    try await stage.reportLogin(in: tab)
    #expect(vault.asked.isEmpty)
    #expect(tab.state.loginOffer == nil)
    #expect(tab.state.saveOffer == nil)
    stage.show(tab)
    try await stage.reportLogin(in: tab)
    await stage.until { vault.asked.count == 2 }
    #expect(Set(vault.asked) == ["logins", "decide"])
  }

  @Test func `an Incognito link stays in the Incognito store`() async throws {
    let stage = try await Stage(isPrivate: true)
    let tab = try stage.open("/page")
    #expect(tab.isPrivate)
    #expect(tab.webView?.configuration.websiteDataStore === stage.source.webView?.configuration.websiteDataStore)
    #expect(tab.webView?.configuration.websiteDataStore.isPersistent == false)
  }
}

enum Release: CaseIterable { case closed, evicted, moved, memoryWarning }

enum Strain: CaseIterable { case savesData, savesPower, smallMemory, ranLow, frontLoading }

enum Permission: CaseIterable {
  case camera, location

  var kind: PageRequestKind { self == .camera ? .capture(camera: true, microphone: false) : .location }

  func ask(_ tab: WebTab, _ frame: WKFrameInfo) async -> WKPermissionDecision {
    guard let view = tab.webView else { return .prompt }
    if self == .camera {
      return await tab.webView(view, decideMediaCapturePermissionsFor: frame.securityOrigin, initiatedBy: frame, type: .camera)
    }
    guard #available(iOS 27.0, *) else { return .prompt }
    return await tab.webView(view, requestGeolocationPermissionFor: frame.securityOrigin, initiatedBy: frame)
  }
}

private final class CountingVault: LoginVault {
  private(set) var asked: [String] = []
  var offersToSave: Bool { true }

  func logins(for origin: LoginOrigin) async -> [SavedLogin] {
    asked.append("logins")
    return [SavedLogin(id: "1", username: "sam", profile: "Personal")]
  }

  func decide(origin: LoginOrigin, username: String, password: String) async -> SaveDecision {
    asked.append("decide")
    return .save
  }

  func save(origin: LoginOrigin, username: String, password: String) async -> Bool { false }
  func password(for login: SavedLogin, origin: LoginOrigin) async -> String? { nil }
}

private final class FrameCatcher: NSObject, WKScriptMessageHandler {
  var frame: WKFrameInfo?

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { frame = message.frameInfo }
}

private final class Stage {
  static let size = CGSize(width: 390, height: 800)
  let site: LocalSite
  let session: WebSession
  let model: AppModel
  let source: WebTab
  private let downloads: URL

  isolated deinit { try? FileManager.default.removeItem(at: downloads) }

  init(isPrivate: Bool = false) async throws {
    site = try await LocalSite()
    let tabs = (["source"] + (0..<5).map { "parked\($0)" }).map {
      CoreTab(id: $0, url: "about:blank", title: "", isPrivate: isPrivate, lastActiveMs: 1)
    }
    model = AppModel(core: PreviewCoreServices(tabs: tabs, selectedId: "source"))
    let folder = FileManager.default.temporaryDirectory.appending(path: "ardia-background-\(UUID().uuidString)", directoryHint: .isDirectory)
    downloads = folder
    session = WebSession(snapshots: TabSnapshotStore(directory: nil), downloads: DownloadCenter(directory: folder), sessions: SessionStateStore(directory: nil))
    session.savesData = { false }
    session.savesPower = { false }
    session.memory = 8_000_000_000
    session.attach(model)
    source = session.show(tabs[0])
    source.webView?.frame.size = Self.size
  }

  func core(_ id: String) -> CoreTab { model.tabs.tabs.first { $0.id == id }! }

  func open(_ path: String, from page: WebTab? = nil, loads: Bool = true) throws -> WebTab {
    session.openInNewTab(site.address(path), from: page ?? source, background: true)
    let core = try #require(model.tabs.tabs.last)
    try #require((session.existingTab(core.id) != nil) == loads)
    return session.tab(for: core)
  }

  func show(_ tab: WebTab) {
    model.selectTab(id: tab.id)
    session.show(core(tab.id))
  }

  func openSecurePage() async throws -> (WebTab, WKFrameInfo) {
    let tab = try open("/page")
    await until { tab.state.title == "page" && !tab.state.isLoading }
    let view = try #require(tab.webView)
    let catcher = FrameCatcher()
    view.configuration.userContentController.add(catcher, name: "frame")
    view.loadHTMLString("<title>secure</title><script>webkit.messageHandlers.frame.postMessage(1)</script>", baseURL: URL(string: "https://example.com/"))
    await until { catcher.frame != nil && tab.state.title == "secure" && !tab.state.isLoading }
    try #require(tab.isWaitingToBeShown)
    return (tab, try #require(catcher.frame))
  }

  func followLink(in tab: WebTab) async throws {
    await until { tab.state.title == "link" && !tab.state.isLoading && tab.state.failure == nil }
    _ = try await tab.webView?.evaluateJavaScript("document.querySelector('a').click()")
    await until { tab.state.failure != nil }
  }

  func reportLogin(in tab: WebTab) async throws {
    tab.state.security = .secure
    let armed = tab.loginArmed.token
    let script = """
      const post = (body) => webkit.messageHandlers.\(PasswordScripts.handler).postMessage(body);
      post({ kind: 'focus' });
      post({ kind: 'submit', armed: '\(armed)', field: '\(armed)', username: 'sam', password: 'secret' });
      """
    _ = try await tab.webView?.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .world(name: PasswordScripts.worldName))
    try await settle(tab)
  }

  func pauseApp(with tab: WebTab, meanwhile: () -> Void) async throws {
    let page = (tab.webView?.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
    try #require(page > 0)
    session.sceneDidEnterBackground()
    try #require(kill(page, SIGSTOP) == 0)
    defer { kill(page, SIGCONT) }
    meanwhile()
    try await settle(source)
  }

  func endProcess(of tab: WebTab) async throws {
    let view = try #require(tab.webView)
    let ended = NSSelectorFromString("_killWebContentProcess")
    let processID = { (view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0 }
    try #require(view.responds(to: ended) && processID() != 0)
    view.perform(ended)
    await until { tab.webView !== view || tab.recovery.awaitsReload }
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
  private var port: UInt16 = 0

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
    port = listener.port?.rawValue ?? 0
  }

  isolated deinit { listener.cancel() }

  func stop() async {
    let (stopped, signal) = AsyncStream.makeStream(of: Void.self)
    listener.stateUpdateHandler = { if case .cancelled = $0 { signal.finish() } }
    listener.cancel()
    for await _ in stopped {}
  }

  func address(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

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
        case "/moved": self.answer(connection, html: "", header: "Location: /broken\r\n", status: "302 Found")
        case "/link": self.answer(connection, html: "<title>link</title><a href='https://localhost:\(self.port)/'>x</a>")
        case "/once" where self.count(of: "/once") > 1: self.answer(connection, html: "<title>link already used</title>")
        case "/file", "/once": self.answer(connection, html: "x", header: "Content-Disposition: attachment; filename=a.zip\r\n")
        default: self.answer(connection, html: "<title>\(path == "/held" ? "held" : "page")</title>")
        }
      }
    }
  }

  private func answer(_ connection: NWConnection, html: String, header: String = "", status: String = "200 OK") {
    let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html\r\n\(header)Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data((head + html).utf8), completion: .contentProcessed { _ in connection.cancel() })
  }
}
#endif
