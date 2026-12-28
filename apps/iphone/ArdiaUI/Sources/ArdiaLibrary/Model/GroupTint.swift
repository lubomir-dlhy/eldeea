import SwiftUI

enum GroupTint {
  static func color(_ name: String?) -> Color? {
    switch name {
    case "blue": .blue
    case "red": .red
    case "yellow": .yellow
    case "green": .green
    case "pink": .pink
    case "purple": .purple
    case "cyan": .cyan
    case "orange": .orange
    case "grey", "gray": .gray
    default: nil
    }
  }
}
