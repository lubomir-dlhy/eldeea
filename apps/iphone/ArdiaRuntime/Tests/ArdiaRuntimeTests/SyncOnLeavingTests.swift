import ArdiaCoreKit
import ArdiaShell
import Foundation
import Synchronization
import Testing
@testable import ArdiaRuntime

@Suite("Sync on leaving", .timeLimit(.minutes(1)))
struct SyncOnLeavingTests {
  final class BackgroundTasks: BackgroundTaskHost {
    var begun: [String] = []
    var ended: [Int] = []
    private var expirations: [() -> Void] = []
    private let endings: AsyncStream<Int>
    private let ending: AsyncStream<Int>.Continuation

    init() {
      (endings, ending) = AsyncStream.makeStream()
    }

    func begin(named name: String, expiration: @escaping () -> Void) -> Int? {
      begun.append(name)
      expirations.append(expiration)
      return begun.count
    }

    func end(_ token: Int) {
      ended.append(token)
      ending.yield(token)
    }

    func expireAll() {
      for expire in expirations { expire() }
    }

    func waitForEnds(_ count: Int = 1) async {
      var left = count
      for await _ in endings {
        left -= 1
        if left == 0 { return }
      }
    }
  }

  nonisolated final class HeldFolder: SyncFolder {
    enum Call: Sendable { case list, write }

    private struct State {
      var held: Call?
      var calls = 0
      var active = 0
      var mostActive = 0
    }

    let inner: CoordinatedSyncFolder
    let reached: AsyncStream<Void>
    private let reaching: AsyncStream<Void>.Continuation
    private let release = DispatchSemaphore(value: 0)
    private let state = Mutex(State())

    init(root: URL) {
      inner = CoordinatedSyncFolder(root: root, securityScoped: false)
      (reached, reaching) = AsyncStream.makeStream()
    }

    var calls: Int { state.withLock { $0.calls } }
    var mostActive: Int { state.withLock { $0.mostActive } }

    func hold(_ call: Call) { state.withLock { $0.held = call } }
    func letGo() { release.signal() }

    func waitUntilHeld() async {
      for await _ in reached { return }
    }

    private func calling<T>(_ call: Call?, _ body: () throws -> T) rethrows -> T {
      let isHeld = state.withLock { state in
        state.calls += 1
        state.active += 1
        state.mostActive = max(state.mostActive, state.active)
        guard let call, state.held == call else { return false }
        state.held = nil
        return true
      }
      defer { state.withLock { $0.active -= 1 } }
      if isHeld {
        reaching.yield()
        release.wait()
      }
      return try body()
    }

    func list(path: String) throws -> [FolderEntry] { try calling(.list) { try inner.list(path: path) } }
    func read(path: String, maxBytes: UInt64) throws -> Data { try calling(nil) { try inner.read(path: path, maxBytes: maxBytes) } }
    func write(path: String, bytes: Data) throws { try calling(.write) { try inner.write(path: path, bytes: bytes) } }
    func createDirectory(path: String) throws { try calling(nil) { try inner.createDirectory(path: path) } }
    func remove(path: String) throws { try calling(nil) { try inner.remove(path: path) } }
    func startDownload(path: String) {}
  }

  static let entropy = Data((0..<32).map { 31 + $0 })
  static let page = "https://opened.example/before-leaving"
  static let secret = "https://incognito.example/"
  static let macFile = "6abnjzk3wzzhixlcgcj7hj6mr4/iutky3sahkwqkz7p7jxbemxovu/maaaaaaaaaaaaaaaaaaaaaaaab.nns"
  static let macWithASpace = "Tk5TMcTNw8xaAqngShgQ5T3adqZdkJA34J3CIEKHuBA4RqqKWP9fNtmLQcajr5fsupwMoSzCaZmaBD0afhK7qoCwsbjf+ecczNCu39tffSqUmwUYyljdxgSNIMeUqDz4MR9Yf6BRP/FCXtSYU51xSzjNspYPLL4uIqmULTNP2pp8sxkNck0kYB8FaAgbQwhGLYUxXEARxm+9wSZyK/Sy6YGr3aRy3un4F5mvByzgxLe5GV5bqDolLdQW/8toY1oFlZh8KIaJpOss8/lrrttmuyt2kZqY7ao2n3UGw7upapLQQzcnBZ90gyQfN4dhTqeowz14aiQDJXu2S6nlGbWhpBP5Zu/o0r2/X0adUk4aRLIWtuD05Jk06PH67HrO2R5tB+uIXBgtba8djpjjRjtkuVWRQ0G3uH/cV2Pnh0PWFj4KMcdIUWnQy99k+1vvaMAKn0q/9EwIlaINIqLMbQn/DTFHGq6rYOeCeKixC/HNrU+luezFX/D8mNQ8GpvKxDQlKxgqtjaMsKmnJ7YLThOUWneR5DEGs3j0HiCblqdwAjVtD+ugojEPNWXEwsTew61qaL82CZLEtTawKU3Ikwrvm6x+dJ7vKr4Svhucbyp8xCpNsD8snuK9eTLstIAryCU5vHvl43oDm3IyL6aEVYw6xUyKlOtrbyWGCGcXeMb8exPJlmbliNfRHApMPcyuyV6b+8rSOSp4y63iKE4pkurVpJTw+m6ZYkQ4J1h1wASPJcHYCr+u7ODUTKHMnouM6Ol80D6HktmYLSvljDy1T/Z47Ge2F2DgVeZKDh9xRHNCeUANz6o5+xQrSAlUiCbKgWKPlSLDvNRJkOWol8RT2MiTsH/4nS5CV6CUCWj3fyNXfuHGeZBoXrxaVBPlMpmfk0QaO0uPl9juKRt6w7pksbbxZhCjGGivCg8THzAddw6aeAtS8GgJ7IdOcdb1ndGLhU/9ipVvJAd9y3ozAkd8pomqOsGrd4yven+UDLcWNmLGUcpshAvrl2ACBK5Q+neWHhUSeH74Nvw1UKTW0TgJmslYqbMrnumTzhHWW2BqUvVc5Kf4U49Ck5h0FZ68gxli3LsseDlyv6+Ydc8kfsEzIYDHZob+pSHj+rtyPpuF277ZXG+labdnVPfk2ChSfwRNLi8VSgqwGzAwNIFXie7gIHHW1KiEbBN0X7mUFE0C5x/VIBStLXkjZLqMadpxX3n2Q5s/J7Romchz5sz7mpxQ4ODvvZD2IeBotB1we63+HlIp8SEnwvBnGp4aOt/xkKTOQbiMgc8WmV2ehPrG5QFhQi93GniF0fljfOvWnXsm8BPzUGpxw6IM5iYacxzmG9kpyx+3Yb12jV5WTZNNliAn2b5QWyiLCMBI5kOFTBns7NOhxOAHmBBXuasXt/lTMhopGUt5"

  let scratch: Scratch
  let folder: HeldFolder
  let tasks = BackgroundTasks()

  init() throws {
    scratch = try Scratch()
    let file = scratch.root.appending(path: "Shared").appending(path: Self.macFile)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #require(Data(base64Encoded: Self.macWithASpace)).write(to: file)
    folder = HeldFolder(root: scratch.root.appending(path: "Shared", directoryHint: .isDirectory))
  }

  func session(_ client: CoreClient, folder: any SyncFolder, store: URL) async throws -> SyncClient {
    let device = try syncNewDeviceId()
    let store = ProtectedLocalStore(directory: store)
    try syncPrepareFresh(store: store, deviceId: device, ghosts: [])
    let start = SyncStart(deviceId: device, entropy: Self.entropy, folderIdentity: "shared", chainSeen: false)
    return try await client.startSync(start, folder: folder, store: store).client
  }

  func phone() async throws -> (sync: SyncCoordinator, runtime: CoreRuntime) {
    let (runtime, _) = await scratch.openRuntime()
    let sync = SyncCoordinator(runtime: runtime, paths: scratch.paths, deviceName: "iPhone")
    sync.background = ExpiringBackgroundWork(host: tasks)
    sync.session = try await session(#require(runtime.client), folder: folder, store: scratch.paths.sync)
    #expect(await sync.cycleNow())
    return (sync, runtime)
  }

  func open(_ url: String, isPrivate: Bool = false, in runtime: CoreRuntime) throws {
    _ = try runtime.apply(.open(url: url, isPrivate: isPrivate, fromAnotherApp: false, spaceId: nil), nowMs: Date().unixMilliseconds)
  }

  func tabsOnAnotherDevice() async throws -> [String] {
    let other = try Scratch()
    let (runtime, _) = await other.openRuntime()
    let reader = try await session(#require(runtime.client), folder: folder.inner, store: other.paths.sync)
    let cycle = try await reader.cycle(LocalBrowsing(deviceName: "Reader", tabs: nil, visits: nil, fetchedDue: []))
    return try #require(cycle.snapshot).view.profiles.flatMap(\.deviceTabs).flatMap(\.tabs).map(\.url)
  }

  func waitUntilIdle(_ sync: SyncCoordinator) async {
    while sync.isCycling { await Task.yield() }
    await Task {}.value
  }

  @Test func leavingPublishesTheNewestTabs() async throws {
    let (sync, runtime) = try await phone()
    try open(Self.page, in: runtime)
    try open(Self.secret, isPrivate: true, in: runtime)
    sync.sceneEnteredBackground()
    await tasks.waitForEnds()
    #expect(tasks.begun == ["ardia.sync"])
    #expect(tasks.ended == [1])
    #expect(try await tabsOnAnotherDevice() == [Self.page])
  }

  @Test func aCycleThatIsAlreadyRunningStillPublishesTheNewestTab() async throws {
    let (sync, runtime) = try await phone()
    folder.hold(.list)
    let running = Task { await sync.cycleNow() }
    await folder.waitUntilHeld()
    try open(Self.page, in: runtime)
    sync.sceneEnteredBackground()
    #expect(tasks.ended.isEmpty)
    folder.letGo()
    await tasks.waitForEnds()
    #expect(await running.value)
    #expect(try await tabsOnAnotherDevice() == [Self.page])
    #expect(folder.mostActive == 1)
  }

  @Test(arguments: [HeldFolder.Call.list, .write])
  func comingBackAfterTimeRanOutLosesNothing(_ call: HeldFolder.Call) async throws {
    let (sync, runtime) = try await phone()
    try open(Self.page, in: runtime)
    folder.hold(call)
    sync.sceneEnteredBackground()
    await folder.waitUntilHeld()
    tasks.expireAll()
    #expect(tasks.ended == [1])
    let back = Task.immediate { await sync.cycleNow() }
    folder.letGo()
    #expect(await back.value)
    #expect(try await tabsOnAnotherDevice() == [Self.page])
    #expect(folder.mostActive == 1)
  }

  @Test func timeRunningOutStopsTheCycleThatWasRunning() async throws {
    let (sync, runtime) = try await phone()
    try open(Self.page, in: runtime)
    folder.hold(.list)
    let running = Task { await sync.cycleNow() }
    await folder.waitUntilHeld()
    sync.sceneEnteredBackground()
    await Task {}.value
    tasks.expireAll()
    folder.letGo()
    #expect(await running.value == false)
    #expect(try await tabsOnAnotherDevice().isEmpty)
    #expect(await sync.cycleNow())
    #expect(try await tabsOnAnotherDevice() == [Self.page])
  }

  @Test func timeRunningOutBeforeTheFolderIsReadTouchesNothing() async throws {
    let (sync, runtime) = try await phone()
    try open(Self.page, in: runtime)
    let calls = folder.calls
    sync.sceneEnteredBackground()
    tasks.expireAll()
    #expect(tasks.ended == [1])
    await Task {}.value
    await waitUntilIdle(sync)
    #expect(folder.calls == calls)

    withObservationTracking { _ = sync.isCycling } onChange: { [tasks] in
      MainActor.assumeIsolated { tasks.expireAll() }
    }
    sync.sceneEnteredBackground()
    await tasks.waitForEnds(2)
    await waitUntilIdle(sync)
    #expect(tasks.ended == [1, 2])
    #expect(folder.calls == calls)
    #expect(await sync.cycleNow())
    #expect(try await tabsOnAnotherDevice() == [Self.page])
  }

  @Test func leavingAndReturningManyTimesRunsOneCycleAtATime() async throws {
    let (sync, runtime) = try await phone()
    for _ in 0..<20 {
      sync.sceneEnteredBackground()
      sync.sceneBecameActive()
    }
    try open(Self.page, in: runtime)
    sync.sceneEnteredBackground()
    await tasks.waitForEnds(21)
    #expect(tasks.ended.sorted() == Array(1...21))
    #expect(folder.mostActive == 1)
    #expect(try await tabsOnAnotherDevice() == [Self.page])
  }

  @Test func aMissingFolderStillEndsTheBackgroundTask() async throws {
    let (sync, runtime) = try await phone()
    try open(Self.page, in: runtime)
    try FileManager.default.removeItem(at: folder.inner.root)
    sync.sceneEnteredBackground()
    await tasks.waitForEnds()
    #expect(tasks.ended == [1])
  }

  @Test func leavingWithoutSyncAsksForNoTime() async throws {
    let (runtime, _) = await scratch.openRuntime()
    let sync = SyncCoordinator(runtime: runtime, paths: scratch.paths, deviceName: "iPhone")
    sync.background = ExpiringBackgroundWork(host: tasks)
    sync.sceneEnteredBackground()
    #expect(tasks.begun.isEmpty)
  }

  @Test func leavingWhileSyncStopsAsksForNoTime() async throws {
    let (sync, _) = try await phone()
    let pairing = SyncPairing(deviceId: "phoneaaaaaaaaaaaaaaaaaaaaa", deviceName: "iPhone", folderBookmark: Data(), folderName: "Shared", folderIdentity: "shared")
    try SyncPairingStore(directory: scratch.paths.sync).save(pairing)
    await sync.start()
    let stopping = Task.immediate { await sync.stop() }
    #expect(sync.isStopping)
    sync.sceneEnteredBackground()
    #expect(tasks.begun.isEmpty)
    #expect(await stopping.value)
  }
}
