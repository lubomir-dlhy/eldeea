#if canImport(UIKit) && canImport(WebKit)
import ArdiaDesign
import Foundation
import WebKit

extension WebTab {
  static let cacheTypes: Set<String> = [
    WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeOfflineWebApplicationCache,
  ]

  static func dataTypes(for scope: SiteDataScope) -> Set<String> {
    switch scope {
    case .cache: cacheTypes
    case .cookiesAndCache: cacheTypes.union([WKWebsiteDataTypeCookies])
    case .everything: WKWebsiteDataStore.allWebsiteDataTypes()
    }
  }

  static func record(_ name: String, matches host: String) -> Bool {
    let name = name.lowercased()
    let host = host.lowercased()
    return host == name || host.hasSuffix("." + name)
  }

  public func hardReload() {
    clear(Self.cacheTypes)
  }

  public func clearSiteData(_ scope: SiteDataScope) {
    clear(Self.dataTypes(for: scope))
  }

  private func clear(_ types: Set<String>) {
    finishElementZap()
    guard let webView, let host = webView.url?.host() ?? state.url?.host() else { return reload() }
    let store = webView.configuration.websiteDataStore
    Task { [weak self] in
      let records = await store.dataRecords(ofTypes: types).filter { Self.record($0.displayName, matches: host) }
      if !records.isEmpty { await store.removeData(ofTypes: types, for: records) }
      guard let self, self.webView === webView else { return }
      if self.state.failure != nil { self.reload() } else { webView.reloadFromOrigin() }
    }
  }
}
#endif
