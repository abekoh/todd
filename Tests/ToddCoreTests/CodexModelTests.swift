import Foundation
import Testing
@testable import ToddCore

@Suite struct CodexModelTests {
    @Test func listsVisibleModels() {
        let json = """
        {"extra": 1, "models": [
          {"slug": "gpt-a", "display_name": "GPT-A", "visibility": "list", "unknown": {"x": null},
           "supported_reasoning_levels": [{"effort": "low", "description": "d"}, {"effort": "ultra"}, {"other": 1}]},
          {"slug": "hidden", "display_name": "Hidden", "visibility": "hide"},
          {"slug": "-option", "visibility": "list"},
          {"slug": "gpt-b", "visibility": "list"},
          "broken"
        ]}
        """
        #expect(CodexModel.parse(Data(json.utf8)) == [
            CodexModel(slug: "gpt-a", name: "GPT-A", efforts: ["low", "ultra"]),
            CodexModel(slug: "gpt-b", name: "gpt-b", efforts: []),
        ])
        #expect(CodexModel.parse(Data("error".utf8)).isEmpty)
    }

    @Test func choosesEfforts() {
        let models = [CodexModel(slug: "gpt-a", name: "GPT-A", efforts: ["low", "ultra"])]
        #expect(CodexModel.efforts(of: nil, in: models) == AgentCommand.efforts)
        #expect(CodexModel.efforts(of: "gpt-a", in: models) == ["low", "ultra"])
    }

    @Test func loadsNothingWithoutCodex() {
        #expect(CodexModel.load(environment: ["PATH": "/nonexistent"]).isEmpty)
    }
}
