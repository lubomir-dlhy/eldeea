nonisolated struct SyncArrivals {
  static let delays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32)]
  static let restPerCycle = 10
  static let waitedPerRest = 10

  private var retries = 0
  private var pending: UInt64 = 0
  private var waited = Duration.zero

  mutating func delay(pending: UInt64, cycleTook: Duration) -> Duration? {
    if pending != self.pending { retries = 0 }
    if pending == 0 { waited = .zero }
    self.pending = pending
    guard pending > 0, retries < Self.delays.count else { return nil }
    return max(Self.delays[retries], cycleTook * Self.restPerCycle, waited / Self.waitedPerRest)
  }

  mutating func retried(after delay: Duration) {
    retries += 1
    waited += delay
  }
}
