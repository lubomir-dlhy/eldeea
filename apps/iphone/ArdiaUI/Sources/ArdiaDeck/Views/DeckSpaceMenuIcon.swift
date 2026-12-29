#if os(iOS)
import ArdiaDesign
import SwiftUI

extension DeckSpace {
  var menuIcon: Image { SpaceIcon.image(emoji ?? symbol) }
}
#endif
