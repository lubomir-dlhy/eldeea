import Testing
@testable import ArdiaShell

@Suite struct NewTabSpaceTests {
  let core = PreviewCoreServices()

  func model(viewing current: String?) -> AppModel {
    let model = AppModel(core: core, signer: SignedWith(key: "secret"), toastClock: ManualClock())
    model.spaceScope = SpaceScope(current: current, defaultId: "home", known: ["home", "work"])
    return model
  }

  func open(_ model: AppModel, isPrivate: Bool = false) throws {
    model.openPage(try core.validateExternalUrl("https://example.com/", source: .typed), isPrivate: isPrivate)
  }

  @Test func `a new tab opens in the space being viewed`() throws {
    let model = model(viewing: "work")
    try open(model)
    #expect(model.selectedTab?.spaceId == "work")
    #expect(model.spaceScope.space(of: try #require(model.selectedTab)) == "work")
  }

  @Test func `the default space leaves the new tab unassigned`() throws {
    let model = model(viewing: "home")
    try open(model)
    #expect(model.selectedTab?.spaceId == nil)
  }

  @Test func `private tabs never take a space`() throws {
    let model = model(viewing: "work")
    try open(model, isPrivate: true)
    #expect(model.selectedTab?.spaceId == nil)
  }

  @Test func `without spaces a new tab stays unassigned`() throws {
    let model = AppModel(core: core, signer: SignedWith(key: "secret"), toastClock: ManualClock())
    try open(model)
    #expect(model.selectedTab?.spaceId == nil)
  }
}
