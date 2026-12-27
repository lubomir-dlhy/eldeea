import Foundation
import Network

nonisolated public struct OnlineRetry: Hashable, Sendable {
  public static let limit = 3

  private var startedAt = 0
  private var failedAt: Int?
  private var isRepeatable = true
  private var retries = 0

  public init() {}

  public mutating func requested(method: String?) {
    isRepeatable = method == nil || method?.uppercased() == "GET"
  }

  public mutating func started(returns: Int) {
    startedAt = returns
    failedAt = nil
  }

  public mutating func failed(_ failure: PageFailure) {
    failedAt = isRepeatable && failure.retriesWhenOnline && NavigationPolicy.isWebPage(failure.failingURL) ? startedAt : nil
  }

  public mutating func committed() {
    retries = 0
  }

  public mutating func personAsked() {
    failedAt = nil
    retries = 0
  }

  public mutating func takeRetry(returns: Int) -> Bool {
    guard let failedAt, returns > failedAt, retries < Self.limit else { return false }
    self.failedAt = nil
    retries += 1
    return true
  }

  public static func systemConnection() -> AsyncStream<Bool> {
    AsyncStream { continuation in
      let monitor = NWPathMonitor()
      monitor.pathUpdateHandler = { continuation.yield($0.status == .satisfied) }
      continuation.onTermination = { _ in monitor.cancel() }
      monitor.start(queue: .global(qos: .utility))
    }
  }
}
