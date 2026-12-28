#if os(iOS)
import SwiftUI
import UIKit

public enum SpaceIcon {
  public static func image(_ raw: String?, fallback: String = "square.stack") -> Image {
    guard let raw, !raw.isEmpty else { return Image(systemName: fallback) }
    let name = raw.hasPrefix("symbol:") ? String(raw.dropFirst(7)) : raw
    if name.unicodeScalars.allSatisfy(\.isASCII) {
      return UIImage(systemName: name) != nil ? Image(systemName: name) : Image(systemName: fallback)
    }
    return Image(uiImage: emoji(name)).renderingMode(.original)
  }

  private static let cache = NSCache<NSString, UIImage>()

  private static func emoji(_ text: String) -> UIImage {
    if let hit = cache.object(forKey: text as NSString) { return hit }
    let font = UIFont.systemFont(ofSize: 20)
    let string = text as NSString
    let size = string.size(withAttributes: [.font: font])
    let side = ceil(max(size.width, size.height))
    let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
      string.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: [.font: font])
    }.withRenderingMode(.alwaysOriginal)
    cache.setObject(image, forKey: text as NSString)
    return image
  }
}
#endif
