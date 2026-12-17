#if canImport(WebKit)
import CryptoKit
import Foundation
import WebKit

public enum SpaceDataStores {
  public static func identifier(for spaceID: String) -> UUID {
    var bytes = Array(SHA256.hash(data: Data("eldeea-space/\(spaceID)".utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }

  @MainActor
  public static func store(for spaceID: String?) -> WKWebsiteDataStore {
    guard let spaceID, !spaceID.isEmpty else { return .default() }
    return WKWebsiteDataStore(forIdentifier: identifier(for: spaceID))
  }
}
#endif
