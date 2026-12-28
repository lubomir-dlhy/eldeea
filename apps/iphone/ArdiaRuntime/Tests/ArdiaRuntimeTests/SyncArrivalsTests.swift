import ArdiaCoreKit
import Foundation
import Testing
@testable import ArdiaRuntime

@Suite("Sync arrivals")
struct SyncArrivalsTests {
  static func retry(_ arrivals: inout SyncArrivals, pending: UInt64) -> Duration? {
    let delay = arrivals.delay(pending: pending, cycleTook: .zero)
    if let delay { arrivals.retried(after: delay) }
    return delay
  }

  static func usedUp(pending: UInt64) -> SyncArrivals {
    var arrivals = SyncArrivals()
    while retry(&arrivals, pending: pending) != nil {}
    return arrivals
  }

  @Test func nothingPendingNeedsNoRetry() {
    var arrivals = SyncArrivals()
    #expect(Self.retry(&arrivals, pending: 0) == nil)
    #expect(Self.retry(&arrivals, pending: 0) == nil)
  }

  @Test func filesThatNeverArriveCostAFixedNumberOfCycles() {
    var arrivals = SyncArrivals()
    #expect(SyncArrivals.delays.map { _ in Self.retry(&arrivals, pending: 3) } == SyncArrivals.delays)
    #expect((0..<50).allSatisfy { _ in Self.retry(&arrivals, pending: 3) == nil })
  }

  @Test func anArrivedOrANewFileStartsOver() {
    var fewer = Self.usedUp(pending: 3)
    #expect(Self.retry(&fewer, pending: 2) == .milliseconds(6200))
    var more = Self.usedUp(pending: 1)
    #expect(Self.retry(&more, pending: 6) == .milliseconds(6200))
    var later = Self.usedUp(pending: 2)
    #expect(Self.retry(&later, pending: 0) == nil)
    #expect(Self.retry(&later, pending: 1) == .seconds(2))
  }

  @Test func aCountThatKeepsChangingEndsUpAtTheTimersPace() {
    var arrivals = SyncArrivals()
    var retries = 0
    while let delay = Self.retry(&arrivals, pending: retries.isMultiple(of: 2) ? 1 : 2), delay < SyncCoordinator.foregroundInterval, retries < 1000 {
      retries += 1
    }
    #expect(retries == 46)
  }

  @Test func onlyARetryUsesUpADelay() {
    var arrivals = SyncArrivals()
    #expect(arrivals.delay(pending: 1, cycleTook: .zero) == .seconds(2))
    #expect(arrivals.delay(pending: 1, cycleTook: .zero) == .seconds(2))
    arrivals.retried(after: .seconds(2))
    #expect(arrivals.delay(pending: 1, cycleTook: .zero) == .seconds(4))
  }

  @Test func slowCyclesRestLonger() {
    var arrivals = SyncArrivals()
    #expect(arrivals.delay(pending: 1, cycleTook: .seconds(3)) == .seconds(30))
    #expect(arrivals.delay(pending: 1, cycleTook: .milliseconds(10)) == .seconds(2))
  }
}

@Suite("Sync arrival retries", .timeLimit(.minutes(1)))
struct SyncArrivalRetryTests {
  final class SleepGate: Sendable {
    let asked: AsyncStream<Duration>
    private let ask: AsyncStream<Duration>.Continuation
    private let opened: AsyncStream<Void>
    private let opening: AsyncStream<Void>.Continuation

    init() {
      (asked, ask) = AsyncStream.makeStream()
      (opened, opening) = AsyncStream.makeStream()
    }

    func open() { opening.yield() }

    nonisolated func pass(_ delay: Duration) { ask.yield(delay) }

    nonisolated func sleep(_ delay: Duration) async throws {
      ask.yield(delay)
      for await _ in opened { return }
      throw CancellationError()
    }
  }

  static let entropy = Data((0..<32).map { 31 + $0 })
  static let chain = "6abnjzk3wzzhixlcgcj7hj6mr4"
  static let appScope = "iutky3sahkwqkz7p7jxbemxovu"

  let scratch: Scratch
  let gate = SleepGate()

  init() throws {
    scratch = try Scratch()
  }

  var shared: URL { scratch.root.appending(path: "Shared", directoryHint: .isDirectory) }
  var scope: URL { shared.appending(path: Self.chain).appending(path: Self.appScope) }

  func session(_ client: CoreClient, store: URL) async throws -> SyncClient {
    let device = try syncNewDeviceId()
    let store = ProtectedLocalStore(directory: store)
    try syncPrepareFresh(store: store, deviceId: device, ghosts: [])
    let start = SyncStart(deviceId: device, entropy: Self.entropy, folderIdentity: "shared", chainSeen: false)
    return try await client.startSync(start, folder: CoordinatedSyncFolder(root: shared, securityScoped: false), store: store).client
  }

  func waiting() async throws -> (sync: SyncCoordinator, file: URL, placeholder: URL) {
    try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
    let (runtime, _) = await scratch.openRuntime()
    let client = try #require(runtime.client)
    let other = try await session(client, store: scratch.root.appending(path: "Other"))
    _ = try await other.cycle(LocalBrowsing(deviceName: "Other phone", tabs: nil, visits: nil, fetchedDue: []))
    let name = try #require(try FileManager.default.contentsOfDirectory(atPath: scope.path(percentEncoded: false)).first)
    let file = scope.appending(path: name)
    let placeholder = scope.appending(path: ".\(name).icloud")
    try FileManager.default.moveItem(at: file, to: placeholder)

    let sync = SyncCoordinator(runtime: runtime, paths: scratch.paths, deviceName: "iPhone")
    sync.arrivalSleep = { [gate] in try await gate.sleep($0) }
    sync.session = try await session(client, store: scratch.paths.sync)
    return (sync, file, placeholder)
  }

  @Test func readsAFileSoonAfterItArrives() async throws {
    let (sync, file, placeholder) = try await waiting()
    var asked = gate.asked.makeAsyncIterator()
    sync.sceneBecameActive()
    #expect(await asked.next() != nil)
    #expect(sync.pending == 1)
    let retry = try #require(sync.arrivalRetry)
    try FileManager.default.moveItem(at: placeholder, to: file)
    gate.open()
    await retry.value
    #expect(sync.pending == 0)
    #expect(sync.view?.devices.contains { $0.name == "Other phone" } == true)
    #expect(sync.arrivalRetry == nil)
    sync.sceneEnteredBackground()
  }

  @Test func stopsRetryingAFileThatNeverArrives() async throws {
    let (sync, _, _) = try await waiting()
    var asked = gate.asked.makeAsyncIterator()
    sync.sceneBecameActive()
    for _ in SyncArrivals.delays {
      #expect(await asked.next() != nil)
      let retry = try #require(sync.arrivalRetry)
      gate.open()
      await retry.value
    }
    #expect(sync.pending == 1)
    #expect(sync.arrivalRetry == nil)
    await sync.cycleNow()
    #expect(sync.arrivalRetry == nil)
    sync.sceneEnteredBackground()
  }

  @Test func aRetryRightAfterACycleIsNotLost() async throws {
    let (sync, _, _) = try await waiting()
    var asked = gate.asked.makeAsyncIterator()
    sync.arrivalSleep = { [gate] in gate.pass($0) }
    sync.sceneBecameActive()
    for _ in SyncArrivals.delays { #expect(await asked.next() != nil) }
    await sync.arrivalRetry?.value
    #expect(await sync.cycleNow())
    #expect(sync.pending == 1)
    #expect(sync.arrivalRetry == nil)
    sync.sceneEnteredBackground()
  }

  @Test(arguments: ["background", "cancel", "stop"])
  func stopsWaiting(_ reason: String) async throws {
    let (sync, file, placeholder) = try await waiting()
    var asked = gate.asked.makeAsyncIterator()
    sync.sceneBecameActive()
    #expect(await asked.next() != nil)
    let retry = try #require(sync.arrivalRetry)
    switch reason {
    case "background": sync.sceneEnteredBackground()
    case "cancel": sync.cancelCycle()
    default: await stopPaired(sync)
    }
    #expect(sync.arrivalRetry == nil)
    try FileManager.default.moveItem(at: placeholder, to: file)
    gate.open()
    await retry.value
    #expect(sync.pending == 1)
    sync.sceneEnteredBackground()
  }

  @Test func theBackgroundNeverSchedulesARetry() async throws {
    let (sync, _, _) = try await waiting()
    await sync.cycleNow(deadline: .seconds(25))
    #expect(sync.pending == 1)
    #expect(sync.arrivalRetry == nil)
  }

  func stopPaired(_ sync: SyncCoordinator) async {
    let pairing = SyncPairing(deviceId: "phoneaaaaaaaaaaaaaaaaaaaaa", deviceName: "iPhone", folderBookmark: Data(), folderName: "Shared", folderIdentity: "shared")
    try? SyncPairingStore(directory: scratch.paths.sync).save(pairing)
    await sync.start()
    #expect(sync.pairing != nil)
    #expect(await sync.stop())
  }
}
