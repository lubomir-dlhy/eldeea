import ArdiaDeck
import ArdiaShell
import LocalAuthentication
import SwiftUI

struct IncognitoLockGate: View {
  let model: AppModel
  let deck: DeckController
  @Environment(\.scenePhase) private var scenePhase
  @State private var asking = false

  private var showsIncognito: Bool {
    switch model.shell.surface {
    case .browsing: model.selectedTab?.isPrivate == true
    case .deck: deck.deck.side == .incognito
    case .start: false
    }
  }

  var body: some View {
    if model.incognitoLocked, showsIncognito {
      ZStack {
        Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
        VStack(spacing: 20) {
          Image(systemName: "lock.fill")
            .font(.system(.largeTitle, weight: .semibold))
            .foregroundStyle(.secondary)
          Text("Incognito Tabs Are Locked")
            .font(.title3.weight(.semibold))
          Button {
            unlock()
          } label: {
            Label("Unlock with Face ID", systemImage: "faceid")
              .padding(.horizontal, 8)
          }
          .buttonStyle(.glassProminent)
          .controlSize(.large)
          .disabled(asking)
        }
      }
      .accessibilityAddTraits(.isModal)
      .transition(.opacity)
      .task(id: scenePhase) { if scenePhase == .active { unlock() } }
    }
  }

  private func unlock() {
    guard !asking else { return }
    asking = true
    Task {
      let context = LAContext()
      let passed = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Unlock your incognito tabs"))) ?? false
      asking = false
      if passed { withAnimation(.snappy(duration: 0.2)) { model.unlockIncognito() } }
    }
  }
}
