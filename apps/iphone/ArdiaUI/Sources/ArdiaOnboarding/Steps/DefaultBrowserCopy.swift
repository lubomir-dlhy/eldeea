nonisolated public enum DefaultBrowserCopy {
  public static let title = "Make Eldeea your default browser"
  public static let subtitle = "Open links from other apps in Eldeea."
  public static let steps = ["Open Eldeea in Settings", "Tap Default Browser App", "Select Eldeea"]
  public static let action = "Open Eldeea in Settings"
  public static let later = "Maybe Later"

  public static func numbered(_ steps: [String] = steps) -> [String] {
    steps.enumerated().map { index, step in "\(index + 1). \(step)" }
  }
}
