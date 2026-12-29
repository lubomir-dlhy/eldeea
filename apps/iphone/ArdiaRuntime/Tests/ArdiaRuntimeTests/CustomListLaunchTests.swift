import ArdiaCoreKit
import ArdiaSettings
import ArdiaShell
import ArdiaWeb
import Foundation
import Testing
import WebKit
@testable import ArdiaRuntime

final class InstalledRuleLists: WKUserContentController {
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

@Suite("Custom filter lists at launch", .serialized, .timeLimit(.minutes(1)))
struct CustomListLaunchTests {
  static let address = "https://lists.example.com/a.txt"
  static let mine = LiveContentRuleSource.myFiltersId

  let scratch: Scratch
  let defaults: UserDefaults
  let suite = "ardia.tests.launch.\(UUID().uuidString)"

  init() throws {
    scratch = try Scratch()
    defaults = try #require(UserDefaults(suiteName: suite))
  }

  struct Launch {
    let runtime: CoreRuntime
    let customLists: CustomFilterLists
    let settings: LiveSettings
    let rules: LiveContentRuleSource
    let blocker: ContentBlocker
    let page = InstalledRuleLists()
  }

  var directory: URL { scratch.root.appending(path: "Lists") }

  func launch(download: @escaping @Sendable (URL) async throws -> Data = { _ in Data("||ads.example^\n".utf8) }) async -> Launch {
    let (runtime, _) = await scratch.openRuntime()
    let sync = SyncCoordinator(runtime: runtime, paths: scratch.paths, deviceName: "Test")
    let customLists = CustomFilterLists(directory: directory, defaults: defaults, download: download)
    let settings = LiveSettings(
      runtime: runtime, sync: sync, vault: LiveLoginVault(sync: sync, currentSpace: { nil }), bundledLists: [], offers: SettingsOffers(),
      customLists: customLists, sites: SiteStore(defaults: defaults))
    let rules = LiveContentRuleSource(runtime: runtime, bundledDirectory: nil, lists: { settings.ruleInputs }, exemptHosts: { [] })
    let launch = Launch(runtime: runtime, customLists: customLists, settings: settings, rules: rules, blocker: ContentBlocker(source: rules))
    launch.blocker.prepare(launch.page, forHost: "a.example", isPrivate: false)
    return launch
  }

  func setUp() async throws -> String {
    let first = await launch()
    await first.settings.start()
    #expect(await first.settings.run(.addList(url: Self.address)))
    #expect(await first.settings.run(.setMyFilters("||mine.example^\n")))
    await first.blocker.refresh(isPrivate: false)
    #expect(first.page.names.count == 2)
    await first.runtime.close()
    return try #require(first.customLists.ids.first)
  }

  func stored() async -> Set<String> {
    Set(await WKContentRuleListStore.default()?.availableIdentifiers() ?? []).filter { $0.hasPrefix("ardia-phone-") }
  }

  func tearDown() async {
    for id in await stored() { try? await WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: id) }
    defaults.removePersistentDomain(forName: suite)
    scratch.remove()
  }

  @Test("A refresh before the list files are read keeps the compiled lists, and the next one uses them without building again")
  func earlyRefreshKeepsLists() async throws {
    let custom = try await setUp()
    let compiled = await stored()
    #expect(compiled.count == 2)
    let manifest = try Data(contentsOf: scratch.rulesCache)
    let next = await launch()
    await next.blocker.refresh(isPrivate: false)
    #expect(await stored() == compiled)
    #expect(try Data(contentsOf: scratch.rulesCache) == manifest)
    await next.settings.start()
    await next.blocker.refresh(isPrivate: false)
    #expect(Set(next.page.names) == compiled)
    #expect(await stored() == compiled)
    #expect((next.rules.ruleCount(for: custom) ?? 0) > 0)
    for spec in await next.rules.ruleLists(isPrivate: false) { #expect(await next.rules.json(for: spec.identifier) == nil) }
    await next.runtime.close()
    await tearDown()
  }

  @Test("A missing or unreadable list file leaves My Filters blocking", arguments: [false, true])
  func brokenFile(unreadable: Bool) async throws {
    let custom = try await setUp()
    let file = directory.appending(path: custom + ".txt")
    try FileManager.default.removeItem(at: file)
    if unreadable { try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) }
    let next = await launch()
    await next.settings.start()
    #expect(next.settings.ruleInputs.map(\.id) == [Self.mine])
    await next.blocker.refresh(isPrivate: false)
    #expect(next.page.names.count == 1)
    await next.runtime.close()
    await tearDown()
  }

  @Test("My Filters block without any custom list")
  func myFiltersOnly() async throws {
    let only = await launch()
    await only.settings.start()
    #expect(await only.settings.run(.setMyFilters("||mine.example^\n")))
    #expect(only.settings.ruleInputs.map(\.id) == [Self.mine])
    await only.blocker.refresh(isPrivate: false)
    #expect(only.page.names.count == 1)
    await only.runtime.close()
    await tearDown()
  }

  @Test("Every load ends with the lists read, also when another load was first or was cancelled")
  func loadsTogether() async throws {
    let custom = try await setUp()
    let lists = CustomFilterLists(directory: directory, defaults: defaults)
    let first = Task { await lists.load() }
    let second = Task {
      await lists.load()
      return lists.isReady && lists.ruleTexts[custom] != nil
    }
    first.cancel()
    #expect(await second.value)
    let cancelled = CustomFilterLists(directory: directory, defaults: defaults)
    let load = Task { await cancelled.load() }
    load.cancel()
    await load.value
    #expect(cancelled.isReady && cancelled.ruleTexts[custom] != nil)
    let watched = CustomFilterLists(directory: directory, defaults: defaults)
    let watchedLoad = Task { await watched.load() }
    while !watched.isReady { await Task.yield() }
    #expect(watched.ruleTexts[custom] != nil)
    await watchedLoad.value
    await tearDown()
  }

  @Test("Lists added or removed while the files are being read stay added or removed")
  func changesWhileReading() async throws {
    let custom = try await setUp()
    let next = await launch()
    let start = Task { await next.settings.start() }
    for _ in 0..<3 { await Task.yield() }
    next.customLists.remove(custom)
    let added = try await next.customLists.add("https://lists.example.com/b.txt", known: []).get()
    await start.value
    #expect(next.customLists.ids == [added])
    #expect(await next.settings.run(.setList(id: custom, on: true)))
    #expect(await next.settings.run(.setList(id: added, on: true)))
    #expect(next.settings.ruleInputs.map(\.id) == [added, Self.mine])
    await next.runtime.close()
    await tearDown()
  }

  @Test("Saved lists block while an update is still downloading")
  func slowUpdate() async throws {
    let custom = try await setUp()
    let (asked, ask) = AsyncStream.makeStream(of: Void.self)
    let (answered, answer) = AsyncStream.makeStream(of: Void.self)
    let next = await launch { _ in
      ask.yield()
      for await _ in answered { break }
      throw URLError(.timedOut)
    }
    let update = Task { await next.settings.run(.updateLists) }
    for await _ in asked { break }
    await next.settings.start()
    #expect(next.settings.ruleInputs.map(\.id) == [custom, Self.mine])
    answer.yield()
    #expect(await update.value == false)
    #expect(next.settings.ruleInputs.map(\.id) == [custom, Self.mine])
    await next.runtime.close()
    await tearDown()
  }

  @Test("A failed build keeps the compiled lists in the store")
  func failedBuild() async throws {
    let (runtime, _) = await scratch.openRuntime()
    var text = "||ads.example^\n"
    let rules = LiveContentRuleSource(
      runtime: runtime, bundledDirectory: nil, lists: { [CoreFilterList(id: "custom", source: .filters(text: text))] }, exemptHosts: { [] })
    let blocker = ContentBlocker(source: rules)
    await blocker.refresh(isPrivate: false)
    let compiled = await stored()
    #expect(compiled.count == 1)
    await runtime.close()
    text = "||other.example^\n"
    await blocker.refresh(isPrivate: false)
    #expect(await stored() == compiled)
    await tearDown()
  }
}
