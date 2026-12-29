#if canImport(UIKit) && canImport(WebKit)
import Foundation
import Testing
import WebKit
@testable import ArdiaWeb

@Suite(.timeLimit(.minutes(1))) struct ContentBlockerOrderTests {
  final class Page: WKUserContentController {
    private(set) var names: [String] = []

    override func add(_ contentRuleList: WKContentRuleList) {
      names.append(contentRuleList.identifier)
      super.add(contentRuleList)
    }

    override func removeAllContentRuleLists() {
      names = []
      super.removeAllContentRuleLists()
    }
  }

  final class HeldRules: ContentRuleSource {
    let prefix = "order-\(UUID().uuidString)-"
    var wanted: String
    let held: String?
    var builds = true
    var pruning: (() -> Void)?
    let asked = AsyncStream.makeStream(of: Void.self)
    let released = AsyncStream.makeStream(of: Void.self)

    init(wanted: String, held: String? = nil) {
      self.wanted = wanted
      self.held = held
    }

    var storePrefix: String? {
      let started = pruning
      pruning = nil
      started?()
      return prefix
    }

    func ruleLists(isPrivate: Bool) async -> [ContentRuleListSpec] {
      [ContentRuleListSpec(identifier: prefix + wanted, version: "1", json: "")].compactMap(\.self)
    }

    func json(for identifier: String) async -> String? {
      guard builds else { return nil }
      if let held, identifier == prefix + held {
        asked.continuation.yield()
        for await _ in released.stream { break }
      }
      return #"[{"trigger":{"url-filter":"ads"},"action":{"type":"block"}}]"#
    }

    func blockersEnabled(forHost host: String?, isPrivate: Bool) -> Bool { true }
  }

  @Test func `an older refresh that finishes last neither installs its lists nor deletes the newer ones`() async throws {
    let store = try #require(WKContentRuleListStore.default())
    let rules = HeldRules(wanted: "old", held: "old")
    let blocker = ContentBlocker(source: rules)
    let page = Page()
    blocker.prepare(page, forHost: "a.example", isPrivate: false)
    let stored = { Set(await store.availableIdentifiers() ?? []).filter { $0.hasPrefix(rules.prefix) } }
    let older = Task { await blocker.refresh(isPrivate: false) }
    for await _ in rules.asked.stream { break }
    rules.wanted = "new"
    await blocker.refresh(isPrivate: false)
    let newest = rules.prefix + "new-1"
    #expect(page.names == [newest])
    rules.released.continuation.yield()
    await older.value
    #expect(page.names == [newest])
    #expect(await stored().contains(newest))
    await blocker.refresh(isPrivate: false)
    #expect(page.names == [newest])
    #expect(await stored() == [newest])
    try await store.removeContentRuleList(forIdentifier: newest)
  }

  @Test func `a refresh that starts while an older one cleans up keeps the list it needs`() async throws {
    let store = try #require(WKContentRuleListStore.default())
    let rules = HeldRules(wanted: "first")
    let blocker = ContentBlocker(source: rules)
    let page = Page()
    blocker.prepare(page, forHost: "a.example", isPrivate: false)
    await blocker.refresh(isPrivate: false)
    let first = rules.prefix + "first-1"
    #expect(page.names == [first])
    var newer: Task<Void, Never>?
    rules.wanted = "second"
    rules.pruning = {
      rules.wanted = "first"
      rules.builds = false
      newer = Task { await blocker.refresh(isPrivate: false) }
    }
    await blocker.refresh(isPrivate: false)
    await newer?.value
    #expect(page.names == [first])
    #expect(Set(await store.availableIdentifiers() ?? []).filter { $0.hasPrefix(rules.prefix) } == [first])
    try await store.removeContentRuleList(forIdentifier: first)
  }
}
#endif
