nonisolated struct SyncArrivals {
  static let delays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32)]
  static let restPerCycle = 10

  private var retries = 0
  private var pending: UInt64 = 0

  mutating func delay(pending: UInt64, changed: UInt64, cycleTook: Duration) -> Duration? {
    let filesArrived = pending < self.pending || (pending > self.pending && changed > 0)
    if filesArrived { retries = 0 }
    self.pending = pending
    guard pending > 0, retries < Self.delays.count else { return nil }
    return max(Self.delays[retries], cycleTook * Self.restPerCycle)
  }

  mutating func retried() {
    retries += 1
  }
}
