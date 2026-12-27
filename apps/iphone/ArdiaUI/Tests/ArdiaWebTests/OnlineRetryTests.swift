import Foundation
import Testing
@testable import ArdiaWeb

@Suite struct OnlineRetryTests {
  private let offline = PageFailure.from(
    domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, failingURL: URL(string: "https://a.example/"), hasCertificate: false)!

  private func failed(_ failure: PageFailure, method: String? = "GET", returns: Int = 0) -> OnlineRetry {
    var retry = OnlineRetry()
    retry.requested(method: method)
    retry.started(returns: returns)
    retry.failed(failure)
    return retry
  }

  private func takes(_ retry: inout OnlineRetry, _ returns: Int) -> Bool { retry.takeRetry(returns: returns) }

  @Test func `a page is retried once for each time the connection returns`() {
    var retry = failed(offline)
    let first = [0, 1, 1, 2].map { takes(&retry, $0) }
    #expect(first == [false, true, false, false])
    retry.started(returns: 1)
    retry.failed(offline)
    let second = [1, 2, 2].map { takes(&retry, $0) }
    #expect(second == [false, true, false])
  }

  @Test func `a connection that keeps dropping stops after a few tries until a page loads or the person asks`() {
    var retry = OnlineRetry()
    func drop(_ returns: Int) -> Bool {
      retry.started(returns: returns)
      retry.failed(offline)
      return retry.takeRetry(returns: returns + 1)
    }
    let dropped = (0..<10).map(drop)
    #expect(dropped == (0..<10).map { $0 < OnlineRetry.limit })
    retry.committed()
    let afterLoading = (10..<20).map(drop)
    #expect(afterLoading.count(where: \.self) == OnlineRetry.limit)
    retry.personAsked()
    let afterAsking = drop(20)
    #expect(afterAsking)
  }

  @Test func `only an address that can be asked for again is retried`() {
    var retries = [
      failed(offline, method: nil), failed(offline, method: "POST"), failed(.crashed), failed(PageFailure.network("", nil)),
      failed(PageFailure.network("", URL(string: "file:///a"))),
    ]
    let taken = retries.indices.map { takes(&retries[$0], 1) }
    #expect(taken == [true, false, false, false, false])
  }
}
