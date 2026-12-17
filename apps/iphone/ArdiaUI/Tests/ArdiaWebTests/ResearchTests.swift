import Foundation
import Testing
@testable import ArdiaWeb

@Suite struct ResearchTests {
  @Test func termsSkipStopWords() {
    #expect(ResearchDigest.terms("What is the best espresso grinder in 2026?") == ["espresso", "grinder", "2026"])
  }

  @Test func excerptKeepsTheMostRelevantParagraphsInPageOrder() {
    let paragraphs = [
      "Welcome to our coffee blog where we talk about many different things every week.",
      "Cookies help us deliver our services and by using them you agree to the policy here.",
      "The best espresso grinder this year is the one with stepless burr adjustment and low retention.",
      "A good espresso grinder costs more than the machine, which surprises most new home baristas.",
    ]
    let excerpt = ResearchDigest.excerpt(paragraphs, query: "best espresso grinder", characterBudget: 200)
    #expect(excerpt == paragraphs[2] + "\n" + paragraphs[3])
    #expect(!excerpt.contains("Cookies"))
    #expect(excerpt.count <= 201)
  }

  @Test func promptNumbersEverySourceAndStaysInBudget() {
    let sources = (1...3).map { index in
      ResearchSource(id: index, url: URL(string: "https://s\(index).com")!, title: "Page \(index)", siteName: "S\(index)",
                     paragraphs: Array(repeating: "Espresso grinders differ in burr size, speed and how much coffee they keep inside.", count: 40))
    }
    let prompt = ResearchDigest.prompt(query: "espresso grinder", sources: sources, characterBudget: 3000)
    #expect(prompt.contains("[1] Page 1 (S1)"))
    #expect(prompt.contains("[3] Page 3 (S3)"))
    #expect(prompt.count < 3400)
  }

  @Test func answersAreBriefUnlessTheQueryAsksForDetail() {
    #expect(ResearchDigest.instructions.contains("Be brief by default"))
    #expect(ResearchDigest.instructions.contains("asks for detail"))
  }

  @Test func answerBlocksReadHeadingsBulletsAndParagraphs() {
    let answer = "**Everest is 8,849 m tall** [1].\n\n## Height\n- Measured in 2020 [1, 2]\n* - Grows 4 mm a year [2]\nSafety tips:\n"
    #expect(ResearchAnswer.blocks(answer) == [
      .paragraph("Everest is 8,849 m tall [1]."),
      .heading("Height"),
      .bullet("Measured in 2020 [1, 2]"),
      .bullet("Grows 4 mm a year [2]"),
      .heading("Safety tips"),
    ])
    #expect(ResearchAnswer.citations(in: answer) == [1, 2])
  }

  @Test func adjacentCitationsFormOneRun() {
    let runs = ResearchAnswer.citationRuns(in: "Tall [2][3, 5]. Old [4].")
    #expect(runs.map(\.numbers) == [[2, 3, 5], [4]])
  }

  @Test func spokenAnswerDropsCitationsAndMarkup() {
    let answer = "Everest is 8,849 m tall [1].\n## Height\n- Measured in 2020 [1, 2]"
    #expect(ResearchAnswer.spoken(answer) == "Everest is 8,849 m tall.\nHeight.\nMeasured in 2020.")
  }
}
