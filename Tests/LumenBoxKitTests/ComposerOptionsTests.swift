import Foundation
import LumenBoxAuth
import LumenBoxContract
import Testing

struct ComposerOptionsTests {
    @Test(arguments: ["", "a@b", "https://host/x", "one /name", "@name ", "/foo bar", "/name "])
    func ordinaryTextHasNoTrigger(text: String) {
        #expect(ComposerTrigger(text) == nil)
    }

    @Test func mentionOnlyReplacesFinalToken() throws {
        let trigger = try #require(ComposerTrigger("请问，@st"))
        #expect(trigger.kind == .mention)
        #expect(trigger.matches("Studio", nil))
        #expect(!trigger.matches("Ada"))
        #expect(trigger.mentioning("Studio Assistant") == "请问，@Studio_Assistant ")
    }

    @Test func skillUsesHostText() throws {
        let trigger = try #require(ComposerTrigger("  /dig"))
        let data = try ContractPackageFiles.data("examples/responses/listSkills.json")
        let skills = try JSONDecoder().decode(SkillPage.self, from: data)
        let skill = try #require(skills.items.first)
        #expect(trigger.kind == .skill)
        #expect(trigger.matches(skill.name))
        #expect(trigger.using(skill) == "  " + skill.useText)
    }

    @Test func onlyApplicablePromptsNotAgentConfigurations() throws {
        let data = Data(#"{"items":[{"name":"Crew","kind":"crew"},{"title":"A","promptTemplate":"Hello"},{"title":"B","promptTemplate":"World","recommendedAgentId":"b"},{"title":"C","promptTemplate":" "}]}"#.utf8)
        #expect(try StarterPrompt.options(from: data, for: "a").map(\.title) == ["A"])
        #expect(try StarterPrompt.options(from: data, for: "b").map(\.title) == ["A", "B"])
    }
}
