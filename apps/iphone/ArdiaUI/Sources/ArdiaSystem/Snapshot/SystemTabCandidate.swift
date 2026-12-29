import Foundation

public nonisolated struct SystemTabCandidate: Hashable, Sendable {
  public var id: String
  public var title: String
  public var url: String
  public var isPrivate: Bool
  public var lastActiveMs: Int64

  public init(id: String, title: String, url: String, isPrivate: Bool, lastActiveMs: Int64) {
    self.id = id
    self.title = title
    self.url = url
    self.isPrivate = isPrivate
    self.lastActiveMs = lastActiveMs
  }

  public static func recentTabs(_ candidates: [SystemTabCandidate]) -> [SystemTab] {
    var shown: [SystemTab] = []
    for candidate in candidates.filter({ !$0.isPrivate }).sorted(by: { $0.lastActiveMs > $1.lastActiveMs }) {
      guard let tab = SystemTab(title: candidate.title, url: candidate.url, tabID: candidate.id).sanitized(), tab.tabID != nil else { continue }
      shown.append(tab)
      if shown.count == SystemSnapshot.recentTabLimit { break }
    }
    return shown
  }
}
