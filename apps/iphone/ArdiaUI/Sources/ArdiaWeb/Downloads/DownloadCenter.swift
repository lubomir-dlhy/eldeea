#if canImport(WebKit)
import ArdiaSystem
import Foundation
import Observation
import Synchronization
import WebKit

@Observable
public final class DownloadCenter: NSObject {
  public struct Item: Identifiable, Hashable {
    public enum Phase: Hashable {
      case running
      case finished(URL)
      case failed(DownloadFailureReason)

      var isFailure: Bool {
        if case .failed = self { true } else { false }
      }
    }

    public let id: UUID
    public var name: String
    public var isPrivate: Bool
    public var startedAt: TimeInterval
    public var received: Int64 = 0
    public var expected: Int64?
    public var phase: Phase = .running
    public var site: String?
    public var source: URL?
  }

  private struct FileMark: Equatable {
    let number: UInt64
    let size: UInt64

    init?(_ file: URL) {
      guard let found = try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)) as NSDictionary else { return nil }
      number = UInt64(found.fileSystemFileNumber())
      size = found.fileSize()
    }
  }

  private struct Attempt {
    let request: URLRequest?
    let configuration: WKWebViewConfiguration?
    var partial: URL?
    var size: Int64?
    var kept: FileMark?
    var resumeData: Data?
    var isResumed = false
  }

  public private(set) var items: [Item] = []
  public private(set) var unseenFailures = 0
  public private(set) var lastFinishedAt: TimeInterval?
  @ObservationIgnored public var onFailure: ((String, DownloadFailureReason) -> Void)?
  @ObservationIgnored public var observer: (any DownloadObserving)?
  @ObservationIgnored private var downloads: [ObjectIdentifier: (id: UUID, download: WKDownload)] = [:]
  @ObservationIgnored private var attempts: [UUID: Attempt] = [:]
  @ObservationIgnored private var progressWatches: [UUID: [NSKeyValueObservation]] = [:]
  @ObservationIgnored private let directory: URL?
  @ObservationIgnored private let now: () -> TimeInterval

  public static let keptFailures = 20

  public init(directory: URL? = DownloadCenter.standardDirectory(), now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.directory = directory
    self.now = now
  }

  public nonisolated static func standardDirectory() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "Downloads", directoryHint: .isDirectory)
  }

  public var running: [RunningDownload] {
    items.compactMap { item in
      guard item.phase == .running else { return nil }
      return RunningDownload(startedAt: item.startedAt, received: item.received, expected: item.expected)
    }
  }

  public func indicator(at time: TimeInterval? = nil) -> DownloadIndicatorState {
    DownloadIndicatorRules.state(running: running, unseenFailures: unseenFailures, lastFinishedAt: lastFinishedAt, now: time ?? now())
  }

  public func nextIndicatorChange(at time: TimeInterval? = nil) -> TimeInterval? {
    DownloadIndicatorRules.nextChange(running: running, lastFinishedAt: lastFinishedAt, now: time ?? now())
  }

  public func markFailuresSeen() {
    unseenFailures = 0
  }

  public func track(_ download: WKDownload, isPrivate: Bool, site: String? = nil) {
    let id = UUID()
    let request = isPrivate ? nil : download.originalRequest.flatMap { $0.httpMethod == "GET" ? $0 : nil }
    attempts[id] = Attempt(request: request, configuration: isPrivate ? nil : download.webView.map(Self.configuration))
    items.append(Item(id: id, name: DownloadName.fallback, isPrivate: isPrivate, startedAt: now(), site: site, source: request?.url))
    follow(download, as: id)
  }

  private static func configuration(of view: WKWebView) -> WKWebViewConfiguration {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = view.configuration.websiteDataStore
    configuration.applicationNameForUserAgent = view.configuration.applicationNameForUserAgent
    return configuration
  }

  public func retry(_ id: UUID) -> Bool {
    guard let index = items.firstIndex(where: { $0.id == id }), items[index].phase.isFailure, let attempt = attempts[id],
      let configuration = attempt.configuration, let request = attempt.request
    else { return false }
    let resumeData = attempt.partial.flatMap(FileMark.init) == attempt.kept ? attempt.resumeData : nil
    let view = WKWebView(frame: .zero, configuration: configuration)
    let begun: @MainActor (WKDownload) -> Void = { [weak self] download in
      withExtendedLifetime(view) { self?.follow(download, as: id) }
    }
    attempts[id]?.resumeData = nil
    if resumeData == nil { removePartial(id) }
    attempts[id]?.kept = nil
    attempts[id]?.isResumed = resumeData != nil
    items[index].phase = .running
    items[index].startedAt = now()
    if resumeData == nil { items[index].received = 0 }
    observer?.downloadChanged(items[index])
    if let resumeData {
      view.resumeDownload(fromResumeData: resumeData, completionHandler: begun)
    } else {
      view.startDownload(using: request, completionHandler: begun)
    }
    return true
  }

  private func restart(_ id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    unfollow(id)
    removePartial(id)
    items[index].phase = .failed(.network)
    if !retry(id) { observer?.downloadChanged(items[index]) }
  }

  public func forget(_ ids: [UUID]) {
    for id in ids where items.first(where: { $0.id == id })?.phase != .running { discard(id) }
  }

  private func discard(_ id: UUID) {
    removePartial(id)
    attempts[id] = nil
  }

  private func removePartial(_ id: UUID) {
    guard let attempt = attempts[id], let file = attempt.partial else { return }
    attempts[id]?.partial = nil
    guard attempt.kept == nil || attempt.kept == FileMark(file) else { return }
    try? FileManager.default.removeItem(at: file)
  }

  private func follow(_ download: WKDownload, as id: UUID) {
    guard items.first(where: { $0.id == id })?.phase == .running else {
      download.cancel { _ in }
      return
    }
    download.delegate = self
    downloads[ObjectIdentifier(download)] = (id, download)
    let progress = download.progress
    let throttle = Mutex(DownloadProgressThrottle())
    progressWatches[id] = [
      progress.observe(\.completedUnitCount, options: [.new]) { [weak self] observed, _ in
        let received = observed.completedUnitCount
        let expected = observed.totalUnitCount > 0 ? observed.totalUnitCount : nil
        let uptime = ProcessInfo.processInfo.systemUptime
        guard throttle.withLock({ $0.admits(received: received, expected: expected, at: uptime) }) else { return }
        Task { @MainActor in self?.update(id, received: received, expected: expected) }
      }
    ]
  }

  public func acceptCancels(from links: SystemLinkCenter) {
    links.installDownloadCanceler { [weak self] id in self?.cancel(id) }
  }

  public func cancel(activityID: String) {
    guard let id = UUID(uuidString: activityID) else { return }
    cancel(id)
  }

  public func cancel(_ id: UUID) {
    downloads.values.first { $0.id == id }?.download.cancel { _ in }
    finish(id, phase: .failed(.cancelled))
  }

  public func forgetPrivate() {
    for entry in downloads.values where items.first(where: { $0.id == entry.id })?.isPrivate == true {
      entry.download.cancel { _ in }
      discard(entry.id)
    }
    items.removeAll { $0.isPrivate && $0.phase == .running }
  }

  private func update(_ id: UUID, received: Int64, expected: Int64?) {
    guard let index = items.firstIndex(where: { $0.id == id }), items[index].phase == .running else { return }
    items[index].received = max(received, 0)
    items[index].expected = expected
    observer?.downloadChanged(items[index])
  }

  private func item(for download: WKDownload) -> UUID? {
    downloads[ObjectIdentifier(download)]?.id
  }

  private func unfollow(_ id: UUID) {
    progressWatches[id]?.forEach { $0.invalidate() }
    progressWatches[id] = nil
    downloads = downloads.filter { $0.value.id != id }
  }

  private func finish(_ id: UUID, phase: Item.Phase) {
    unfollow(id)
    guard let index = items.firstIndex(where: { $0.id == id }), items[index].phase == .running else { return }
    items[index].phase = phase
    if phase.isFailure, items[index].isPrivate || attempts[id]?.resumeData == nil { removePartial(id) }
    if !phase.isFailure || items[index].isPrivate { attempts[id] = nil }
    observer?.downloadChanged(items[index])
    switch phase {
    case .finished:
      lastFinishedAt = now()
    case .failed(let reason) where reason != .cancelled:
      unseenFailures += 1
      onFailure?(items[index].name, reason)
    default:
      break
    }
    let failures = items.indices.filter { if case .failed = items[$0].phase { true } else { false } }
    if failures.count > Self.keptFailures {
      let drop = Set(failures.prefix(failures.count - Self.keptFailures).map { items[$0].id })
      drop.forEach(discard)
      items.removeAll { drop.contains($0.id) }
    }
  }

  func destination(for name: String) -> URL? {
    guard let directory else { return nil }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    let unique = DownloadName.unique(name) { candidate in
      FileManager.default.fileExists(atPath: directory.appending(path: candidate).path(percentEncoded: false))
    }
    return directory.appending(path: unique)
  }
}

@MainActor public protocol DownloadObserving: AnyObject {
  func downloadChanged(_ item: DownloadCenter.Item)
}

extension DownloadCenter: WKDownloadDelegate {
  public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
    guard let id = item(for: download) else { return nil }
    let name = DownloadName.shown(suggested: suggestedFilename, url: response.url)
    if let index = items.firstIndex(where: { $0.id == id }) {
      items[index].name = name
      if response.expectedContentLength > 0 { items[index].expected = response.expectedContentLength }
    }
    guard let url = destination(for: name) else {
      finish(id, phase: .failed(.cannotWrite))
      return nil
    }
    if let index = items.firstIndex(where: { $0.id == id }) {
      attempts[id]?.partial = url
      attempts[id]?.size = response.expectedContentLength > 0 ? response.expectedContentLength : nil
      items[index].name = url.lastPathComponent
      observer?.downloadChanged(items[index])
    }
    return url
  }

  public func download(
    _ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> WKDownload.RedirectPolicy {
    let wasSecure = response.url?.scheme?.lowercased() == "https"
    let staysSecure = request.url?.scheme?.lowercased() == "https"
    guard !wasSecure || staysSecure else {
      if let id = item(for: download) { finish(id, phase: .failed(.insecureRedirect)) }
      return .cancel
    }
    return .allow
  }

  public func downloadDidFinish(_ download: WKDownload) {
    guard let id = item(for: download), let directory else { return }
    let final = download.progress
    if let index = items.firstIndex(where: { $0.id == id }), final.completedUnitCount > items[index].received {
      items[index].received = final.completedUnitCount
    }
    guard let item = items.first(where: { $0.id == id }) else { return }
    let file = directory.appending(path: item.name)
    if let attempt = attempts[id], attempt.isResumed, attempt.size.map(UInt64.init) != FileMark(file)?.size { return restart(id) }
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path(percentEncoded: false))
    finish(id, phase: .finished(file))
  }

  public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
    guard let id = item(for: download) else { return }
    let error = error as NSError
    if let attempt = attempts[id], !attempt.isResumed, attempt.size != nil {
      attempts[id]?.resumeData = resumeData
      attempts[id]?.kept = attempt.partial.flatMap(FileMark.init)
    }
    finish(id, phase: .failed(DownloadFailureReason.from(domain: error.domain, code: error.code)))
  }
}
#endif
