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

  private struct Kept {
    let copy: URL
    let file: URL
    let resumeData: Data
  }

  private struct Attempt {
    let request: URLRequest?
    let configuration: WKWebViewConfiguration?
    var run = 0
    var name = DownloadName.fallback
    var type: String?
    var size: Int64?
    var hasValidator = false
    var file: URL?
    var kept: Kept?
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
  @ObservationIgnored private let parts: URL?
  @ObservationIgnored private let now: () -> TimeInterval

  public static let keptFailures = 20
  static let overlap: Int64 = 1 << 16

  public init(
    directory: URL? = DownloadCenter.standardDirectory(), parts: URL? = DownloadCenter.standardParts(),
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.directory = directory
    self.parts = parts
    self.now = now
    super.init()
    remove(parts)
  }

  public nonisolated static func standardDirectory() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "Downloads", directoryHint: .isDirectory)
  }

  public nonisolated static func standardParts() -> URL? {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "UnfinishedDownloads", directoryHint: .isDirectory)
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
    let attempt = Attempt(request: request, configuration: isPrivate ? nil : download.webView.map(Self.configuration))
    attempts[id] = attempt
    items.append(Item(id: id, name: DownloadName.fallback, isPrivate: isPrivate, startedAt: now(), site: site, source: request?.url))
    follow(download, as: id, during: attempt)
  }

  private static func configuration(of view: WKWebView) -> WKWebViewConfiguration {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = view.configuration.websiteDataStore
    configuration.applicationNameForUserAgent = view.configuration.applicationNameForUserAgent
    return configuration
  }

  public func retry(_ id: UUID) -> Bool {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
    return !items[index].phase.isFailure || begin(id, at: index, resuming: true)
  }

  private func begin(_ id: UUID, at index: Int, resuming: Bool) -> Bool {
    guard var attempt = attempts[id], let configuration = attempt.configuration, let request = attempt.request else { return false }
    let kept = resuming ? attempt.kept.flatMap { Self.prepare($0) ? $0 : nil } : nil
    attempt.run += 1
    attempt.file = kept?.file
    attempt.isResumed = kept != nil
    attempts[id] = attempt
    items[index].phase = .running
    items[index].startedAt = now()
    if kept == nil { items[index].received = 0 }
    observer?.downloadChanged(items[index])
    let view = WKWebView(frame: .zero, configuration: configuration)
    let begun: @MainActor (WKDownload) -> Void = { [weak self, attempt] download in
      withExtendedLifetime(view) { self?.follow(download, as: id, during: attempt) }
    }
    if let kept {
      view.resumeDownload(fromResumeData: kept.resumeData, completionHandler: begun)
    } else {
      view.startDownload(using: request, completionHandler: begun)
    }
    return true
  }

  private static func prepare(_ kept: Kept) -> Bool {
    guard let size = size(of: kept.copy), size >= 2 * overlap, (try? FileManager.default.copyItem(at: kept.copy, to: kept.file)) != nil else { return false }
    return (try? FileHandle(forWritingTo: kept.file).truncate(atOffset: UInt64(size - overlap))) != nil
  }

  private static func isSound(_ file: URL, continuing kept: Kept) -> Bool {
    guard let size = size(of: kept.copy), let start = sample(kept.copy, at: 0), let end = sample(kept.copy, at: size - overlap) else { return false }
    return sample(file, at: size - overlap) == end || sample(file, at: 0) != start
  }

  private static func sample(_ file: URL, at offset: Int64) -> Data? {
    guard let handle = try? FileHandle(forReadingFrom: file), (try? handle.seek(toOffset: UInt64(offset))) != nil else { return nil }
    return try? handle.read(upToCount: Int(overlap))
  }

  public func forget(_ ids: [UUID]) {
    for id in ids where items.first(where: { $0.id == id })?.phase != .running { discard(id) }
  }

  private func discard(_ id: UUID) {
    remove(attempts[id]?.file)
    dropKept(id)
    attempts[id] = nil
  }

  private func dropKept(_ id: UUID) {
    remove(attempts[id]?.kept?.copy)
    attempts[id]?.kept = nil
  }

  private func remove(_ file: URL?) {
    if let file { try? FileManager.default.removeItem(at: file) }
  }

  private func follow(_ download: WKDownload, as id: UUID, during attempt: Attempt) {
    guard items.first(where: { $0.id == id })?.phase == .running, attempts[id]?.run == attempt.run else {
      stop(download, writing: attempt.file)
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
    if let entry = downloads.values.first(where: { $0.id == id }) { stop(entry.download, writing: attempts[id]?.file) }
    finish(id, phase: .failed(.cancelled))
  }

  private func stop(_ download: WKDownload, writing file: URL?) {
    download.cancel { [weak self] _ in self?.remove(file) }
  }

  public func forgetPrivate() {
    for entry in downloads.values where items.first(where: { $0.id == entry.id })?.isPrivate == true {
      stop(entry.download, writing: attempts[entry.id]?.file)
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
    remove(attempts[id]?.file)
    attempts[id]?.file = nil
    if phase == .failed(.cancelled) { dropKept(id) }
    if !phase.isFailure || items[index].isPrivate { discard(id) }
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

  private func destination(for name: String, of id: UUID) -> URL? {
    guard let directory else { return nil }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    let unique = DownloadName.unique(name) { candidate in
      items.contains { $0.id != id && $0.phase == .running && $0.name == candidate }
        || FileManager.default.fileExists(atPath: directory.appending(path: candidate).path(percentEncoded: false))
    }
    return directory.appending(path: unique)
  }
}

@MainActor public protocol DownloadObserving: AnyObject {
  func downloadChanged(_ item: DownloadCenter.Item)
}

extension DownloadCenter: WKDownloadDelegate {
  public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
    guard let id = item(for: download), let index = items.firstIndex(where: { $0.id == id }), let attempt = attempts[id] else { return nil }
    if attempt.run > 0, Self.isRefusal(response, insteadOf: attempt.type) {
      finish(id, phase: .failed(.noFile))
      return nil
    }
    let name = DownloadName.shown(suggested: suggestedFilename, url: response.url)
    guard let shown = destination(for: name, of: id), let file = parts?.appending(path: UUID().uuidString),
      (try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
    else {
      finish(id, phase: .failed(.cannotWrite))
      return nil
    }
    dropKept(id)
    let size = response.expectedContentLength > 0 ? response.expectedContentLength : nil
    attempts[id]?.name = name
    attempts[id]?.type = attempt.type ?? response.mimeType
    attempts[id]?.size = size
    attempts[id]?.hasValidator = Self.hasValidator(response)
    attempts[id]?.file = file
    items[index].name = shown.lastPathComponent
    if let size { items[index].expected = size }
    observer?.downloadChanged(items[index])
    return file
  }

  private static func hasValidator(_ response: URLResponse) -> Bool {
    guard let response = response as? HTTPURLResponse else { return false }
    guard let tag = response.value(forHTTPHeaderField: "ETag") else { return response.value(forHTTPHeaderField: "Last-Modified") != nil }
    return tag.hasPrefix("\"")
  }

  private static func isRefusal(_ response: URLResponse, insteadOf type: String?) -> Bool {
    let pages = ["text/html", "application/xhtml+xml"]
    let http = response as? HTTPURLResponse
    if let http, http.statusCode >= 400 { return true }
    if ResponseDownload.wanted(canShow: true, isMainFrame: true, disposition: http?.value(forHTTPHeaderField: "Content-Disposition")) { return false }
    guard let type, let found = response.mimeType else { return false }
    return pages.contains(found) && !pages.contains(type)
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
    guard let id = item(for: download), let index = items.firstIndex(where: { $0.id == id }), let attempt = attempts[id], let file = attempt.file else { return }
    items[index].received = max(items[index].received, download.progress.completedUnitCount)
    if attempt.isResumed, attempt.size != Self.size(of: file) || attempt.kept.map({ Self.isSound(file, continuing: $0) }) != true {
      unfollow(id)
      remove(file)
      _ = begin(id, at: index, resuming: false)
      return
    }
    guard let shown = destination(for: attempt.name, of: id), (try? FileManager.default.moveItem(at: file, to: shown)) != nil else {
      return finish(id, phase: .failed(.cannotWrite))
    }
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: shown.path(percentEncoded: false))
    items[index].name = shown.lastPathComponent
    finish(id, phase: .finished(shown))
  }

  private static func size(of file: URL) -> Int64? {
    (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.size] as? Int64
  }

  public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
    guard let id = item(for: download) else { return }
    let error = error as NSError
    if let attempt = attempts[id], !attempt.isResumed, attempt.hasValidator, attempt.size != nil, let resumeData, let file = attempt.file {
      let copy = file.appendingPathExtension("kept")
      if (try? FileManager.default.moveItem(at: file, to: copy)) != nil { attempts[id]?.kept = Kept(copy: copy, file: file, resumeData: resumeData) }
    }
    finish(id, phase: .failed(DownloadFailureReason.from(domain: error.domain, code: error.code)))
  }
}
#endif
