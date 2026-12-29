#if canImport(UIKit) && canImport(WebKit)
import ArdiaShell
import Foundation
import Network
import Testing
import WebKit
@testable import ArdiaWeb

@Suite(.serialized, .timeLimit(.minutes(1))) struct EndedProcessTests {
  @Test(arguments: [false, true])
  func `a tab whose process ended behind another comes back as it was left`(isPrivate: Bool) async throws {
    let stage = try await EndedStage(isPrivate: isPrivate)
    let tab = try await stage.openForm()
    try await stage.leave(tab)
    try await stage.endProcess(of: tab)
    stage.back()
    await stage.until { tab.state.title == "two" && !tab.state.isLoading }
    #expect(try await stage.value(of: "textarea", in: tab) == "half a comment")
    #expect(tab.webView?.backForwardList.backList.map(\.url) == [stage.address("/one")])
    #expect(tab.webView?.backForwardList.forwardList.isEmpty == true)
    let view = tab.webView
    try await stage.leave(tab)
    stage.back()
    #expect(tab.webView === view)
    #expect(view?.isLoading == false)
  }

  @Test func `the open tab comes back as it was when its process ends while the app is away`() async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    try await stage.hide(tab)
    try await stage.endProcess(of: tab)
    await stage.until { !tab.recovery.isReloading && !tab.state.isLoading && tab.state.title == "two" }
    #expect(try await stage.value(of: "textarea", in: tab) == "half a comment")
    #expect(tab.webView?.backForwardList.backList.map(\.url) == [stage.address("/one")])
  }

  @Test func `a tab we unload after its process ended still comes back as it was left`() async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    try await stage.leave(tab)
    try await stage.endProcess(of: tab)
    stage.session.didReceiveMemoryWarning()
    #expect(tab.webView == nil)
    stage.back()
    await stage.until { tab.state.title == "two" && !tab.state.isLoading }
    #expect(try await stage.value(of: "textarea", in: tab) == "half a comment")
    #expect(tab.webView?.backForwardList.backList.map(\.url) == [stage.address("/one")])
    #expect(!tab.recovery.awaitsReload)
    let loads = tab.state.loadGeneration
    try await stage.leave(tab)
    stage.back()
    _ = try await stage.value(of: "textarea", in: tab)
    #expect(tab.state.loadGeneration == loads)
  }

  @Test(arguments: ["/sent", "/sent-no-store"], [true, false])
  func `a form that was sent is not sent again`(path: String, ends: Bool) async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    _ = try await tab.webView?.evaluateJavaScript("const f=document.querySelector('form');f.method='post';f.action='\(path)';f.submit();1")
    await stage.until { tab.state.title == String(path.dropFirst()) && !tab.state.isLoading }
    #expect(stage.posts == 1)
    try await stage.leave(tab)
    if ends { try await stage.endProcess(of: tab) } else { tab.unload() }
    stage.back()
    await stage.until { tab.webView?.url != nil && tab.webView?.title == String(path.dropFirst()) && !tab.state.isLoading }
    #expect(stage.posts == 1)
    #expect(tab.state.failure == nil)
    #expect(tab.state.title == String(path.dropFirst()))
  }

  @Test func `a password is not put back`() async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    try await stage.leave(tab)
    let kept = try #require(tab.webView?.interactionState as? Data)
    #expect(!kept.holds("open sesame"))
    try await stage.endProcess(of: tab)
    stage.back()
    await stage.until { tab.state.title == "two" && !tab.state.isLoading }
    #expect(try await stage.value(of: "input", in: tab) == "")
  }

  @Test func `a password the page made readable comes back no more than after our own unload`() async throws {
    var values: [String?] = []
    for ends in [false, true] {
      let stage = try await EndedStage()
      let tab = try await stage.openForm()
      _ = try await tab.webView?.evaluateJavaScript("document.querySelector('input').type='text';1")
      try await stage.leave(tab)
      if ends { try await stage.endProcess(of: tab) } else { tab.unload() }
      stage.back()
      await stage.until { tab.state.title == "two" && !tab.state.isLoading }
      values.append(try await stage.value(of: "input", in: tab))
    }
    #expect(values[0] == values[1])
  }

  @Test(arguments: [false, true])
  func `a page whose process ends while hiding items comes back`(leaves: Bool) async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    await stage.until { tab.state.canHideItems }
    tab.startElementZap()
    #expect(tab.state.isZapping)
    if leaves { try await stage.leave(tab) }
    try await stage.endProcess(of: tab)
    #expect(!tab.state.isZapping)
    if leaves { stage.back() }
    await stage.until { !tab.recovery.isReloading && !tab.state.isLoading && tab.state.title == "two" }
    #expect(try await stage.value(of: "textarea", in: tab) == (leaves ? "half a comment" : ""))
  }

  @Test(arguments: Question.allCases)
  func `a question on a tab left behind is dropped when its process ends`(question: Question) async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    let asking = try await stage.ask(question, in: tab)
    await stage.until { tab.state.request != nil }
    let request = try #require(tab.state.request)
    try await stage.leave(tab, untilSaved: false)
    try await stage.endProcess(of: tab)
    #expect(request.isAnswered)
    #expect(tab.state.requests.isEmpty)
    if let asking { #expect(await asking.value == .deny) }
    stage.back()
    #expect(tab.state.request == nil)
  }

  @Test(arguments: ["location.href='/three'", "history.pushState(0,'','/three')"])
  func `a page that moved on by itself does not go back to where it was left`(move: String) async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    try await stage.leave(tab)
    _ = try await tab.webView?.evaluateJavaScript("\(move);1")
    await stage.until { tab.state.url == stage.address("/three") && !tab.state.isLoading }
    try await stage.endProcess(of: tab)
    stage.back()
    await stage.until { tab.state.title == "three" && !tab.state.isLoading }
    #expect(tab.state.url == stage.address("/three"))
  }

  @Test func `a tab left before its page arrives goes on to that page`() async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    tab.load(stage.address("/held"))
    await stage.until { stage.requests.contains("/held") }
    try await stage.leave(tab)
    try await stage.endProcess(of: tab)
    stage.release()
    stage.back()
    await stage.until { tab.state.title == "held" && !tab.state.isLoading }
    #expect(tab.state.url == stage.address("/held"))
  }

  @Test func `a tab that keeps losing its process comes back each time and still ends in the error page when open`() async throws {
    let stage = try await EndedStage()
    let tab = try await stage.openForm()
    for _ in 0..<3 {
      try await stage.leave(tab)
      try await stage.endProcess(of: tab)
      stage.back()
      await stage.until { tab.state.title == "two" && !tab.state.isLoading && tab.webView?.isLoading == false }
      #expect(tab.state.failure == nil)
      #expect(!tab.recovery.awaitsReload)
      #expect(try await stage.value(of: "textarea", in: tab) == "half a comment")
    }
    try await stage.endProcess(of: tab)
    #expect(tab.state.failure?.kind == PageFailure.crashed.kind)
  }
}

enum Question: CaseIterable { case alert, confirm, prompt, download, camera, location }

private final class FrameHolder: NSObject, WKScriptMessageHandler {
  var frame: WKFrameInfo?

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { frame = message.frameInfo }
}

private extension Data {
  func holds(_ text: String) -> Bool {
    [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian].contains { encoding in
      text.data(using: encoding).map { range(of: $0) != nil } ?? false
    }
  }
}

private final class EndedStage {
  let session: WebSession
  private(set) var requests: [String] = []
  private(set) var posts = 0
  private let tabs: [CoreTab]
  private let listener: NWListener
  private var held: [NWConnection] = []
  private let window: UIWindow
  private var holds = true

  init(isPrivate: Bool = false) async throws {
    tabs = ["form", "other"].map { CoreTab(id: $0, url: "about:blank", title: "", isPrivate: isPrivate, lastActiveMs: 1) }
    session = WebSession(snapshots: TabSnapshotStore(directory: nil), sessions: SessionStateStore(directory: nil))
    window = try #require((UIWindow.self as NSObject.Type).init() as? UIWindow)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
    window.isHidden = false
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

  isolated deinit {
    listener.cancel()
    window.isHidden = true
  }

  func address(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(path)")! }

  func leave(_ tab: WebTab, untilSaved: Bool = true) async throws {
    session.show(tabs[1])
    try await hide(tab, untilSaved: untilSaved)
  }

  func hide(_ tab: WebTab, untilSaved: Bool = true) async throws {
    let view = try #require(tab.webView)
    view.removeFromSuperview()
    guard untilSaved, view.url == address("/two") else { return }
    await until { (view.interactionState as? Data)?.holds("half a comment") == true }
  }

  func back() {
    if let view = session.show(tabs[0]).webView { window.addSubview(view) }
  }

  func openForm() async throws -> WebTab {
    let tab = session.show(tabs[0])
    if let view = tab.webView {
      view.frame = window.bounds
      window.addSubview(view)
    }
    tab.load(address("/one"))
    await until { tab.state.title == "one" && !tab.state.isLoading }
    _ = try await tab.webView?.callAsyncJavaScript("await new Promise(r => setTimeout(r)); location.href = '/two'", arguments: [:], in: nil, contentWorld: .page)
    await until { tab.state.title == "two" && !tab.state.isLoading }
    _ = try await tab.webView?.evaluateJavaScript("document.querySelector('textarea').value='half a comment';document.querySelector('input').value='open sesame';1")
    return tab
  }

  func ask(_ question: Question, in tab: WebTab) async throws -> Task<WKPermissionDecision, Never>? {
    let view = try #require(tab.webView)
    switch question {
    case .alert, .confirm, .prompt:
      _ = try await view.evaluateJavaScript("setTimeout(() => \(question)('hello'));1")
      return nil
    case .download:
      _ = try await view.evaluateJavaScript("location.href='/file';1")
      return nil
    case .camera, .location:
      let holder = FrameHolder()
      view.configuration.userContentController.add(holder, name: "frame")
      view.loadHTMLString("<title>secure</title><script>webkit.messageHandlers.frame.postMessage(1)</script>", baseURL: URL(string: "https://example.com/"))
      await until { holder.frame != nil && tab.state.title == "secure" && !tab.state.isLoading }
      let frame = try #require(holder.frame)
      return Task {
        if question == .camera {
          return await tab.webView(view, decideMediaCapturePermissionsFor: frame.securityOrigin, initiatedBy: frame, type: .camera)
        }
        guard #available(iOS 27.0, *) else { return .prompt }
        return await tab.webView(view, requestGeolocationPermissionFor: frame.securityOrigin, initiatedBy: frame)
      }
    }
  }

  func value(of field: String, in tab: WebTab) async throws -> String? {
    try await tab.webView?.evaluateJavaScript("document.querySelector('\(field)').value") as? String
  }

  func endProcess(of tab: WebTab) async throws {
    let view = try #require(tab.webView)
    let process = (view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
    try #require(process > 1)
    let before = tab.recovery
    try #require(kill(process, SIGKILL) == 0)
    await until { tab.recovery != before }
  }

  func until(_ met: () -> Bool) async {
    while !met(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
  }

  func release() {
    holds = false
    for connection in held { answer(connection, title: "held") }
    held.removeAll()
  }

  private func read(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
        guard let self, line.count > 1 else { return connection.cancel() }
        self.requests.append(String(line[1]))
        if line[0] == "POST" { self.posts += 1 }
        if line[1] == "/held", self.holds { return self.held.append(connection) }
        self.answer(connection, title: String(line[1].dropFirst()))
      }
    }
  }

  private func answer(_ connection: NWConnection, title: String) {
    let html = "<title>\(title)</title><form><textarea></textarea><input type=password></form><video></video>"
    let kind = title == "file" ? "Content-Disposition: attachment; filename=a.zip\r\n" : title == "sent-no-store" ? "Cache-Control: no-store\r\n" : ""
    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\(kind)Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data((head + html).utf8), completion: .contentProcessed { _ in connection.cancel() })
  }
}
#endif
