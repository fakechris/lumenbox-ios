import Foundation
import Testing
@testable import LumenBoxAuth

struct CardSurfaceTests {
    @Test func editsAndPatches() throws {
        let drawing = #"""
        [{"updateComponents":{"surfaceId":"release","components":[
            {"component":"Column","id":"root","children":["name","notify","table","submit"]},
            {"component":"Button","id":"submit","action":{"event":{"name":"send","context":{
                "owner":{"path":"/form/name"},"notify":{"path":"/notify"},"picked":{"path":"/selected"},"batch":7
            }}}},
            {"component":"CheckBox","id":"notify","value":{"path":"/notify"}},
            {"component":"Table","id":"table","value":{"path":"/selected"}},
            {"component":"TextField","id":"name","value":{"path":"/form/name"}}
        ]}},{"updateDataModel":{"path":"/","value":{"form":{"name":""},"notify":false,"selected":[]}}},
        {"deleteSurface":{"surfaceId":"other"}}]
        """#
        var card = CardSurface(surfaceId: "release", a2ui: drawing)
        let nodes = try #require(card.roots.first?.children)
        try #require(nodes.map(\.id) == ["name", "notify", "table", "submit"])
        card.set("Mina", for: nodes[0])
        card.set(true, for: nodes[1])
        card.set(["b"], for: nodes[2])
        card.refresh(surfaceId: "release", a2ui: String(drawing.dropLast()) + #",{"updateDataModel":{"path":"/other","value":8}}]"#)
        let button = try #require(card.event("action", of: nodes[3]))
        #expect(button.contextJson == #"{"batch":7,"notify":true,"owner":"Mina","picked":["b"]}"#)
        card.refresh(surfaceId: "release", a2ui: drawing.replacingOccurrences(of: #""name":"""#, with: #""name":"Sam""#))
        #expect(card.read("/form/name") as? String == "Sam")
    }

    @Test func templateAndExpressions() throws {
        let drawing = #"""
        [{"updateComponents":{"components":[
          {"id":"root","component":"List","children":{"componentId":"item","path":"/items"}},
          {"id":"item","component":"Text","text":{"path":"label"}}
        ]}},{"updateDataModel":{"value":{"items":[{"label":"One"},{"label":"Two"}],"n":2}}},
        {"updateDataModel":{"path":"/items/1/label","value":"New"}}]
        """#
        let card = CardSurface(surfaceId: "s", a2ui: drawing)
        let rows = try #require(card.roots.first?.children)
        #expect(rows.compactMap { card.value("text", of: $0) as? String } == ["One", "New"])
        #expect(card.evaluate("formatString", ["value": "${multiply(a: ${/n}, b: 40)} g"], scope: "") as? String == "80 g")
    }

    @Test func rootlessLayoutsDoNotRepeatNestedContent() {
        let card = CardSurface(surfaceId: "s", a2ui: #"""
        [{"updateComponents":{"components":[
            {"id":"tabs","component":"Tabs","tabs":[{"child":"modal"}]},
            {"id":"modal","component":"Modal","trigger":"open","content":"list"},
            {"id":"open","component":"Text"},
            {"id":"list","component":"List","children":{"componentId":"item","path":"/rows"}},
            {"id":"item","component":"Text"}
        ]}}]
        """#)
        #expect(card.roots.map(\.id) == ["tabs"])
    }

    @Test func boundedAndIsolated() throws {
        let drawing = #"""
        [{"updateComponents":{"components":[{"id":"root","component":"Column","children":["root","missing","decision"]},
          {"id":"decision","component":"Approve","onReject":{"event":{"name":"reject"}}}]}},
          {"updateComponents":{"surfaceId":"elsewhere","components":[{"id":"root","component":"Text"}]}}]
        """#
        let card = CardSurface(surfaceId: "s", a2ui: drawing)
        let first = try #require(card.roots.first)
        #expect(first.children.count == 1)
        let hold = try #require(first.children.first.flatMap { card.event("onReject", of: $0) })
        #expect(hold.action == "reject")
        #expect(hold.contextJson == nil)
        let removed = String(drawing.dropLast()) + #",{"deleteSurface":{"surfaceId":"s"}}]"#
        #expect(CardSurface(surfaceId: "s", a2ui: removed).roots.isEmpty)
        #expect(CardSurface(surfaceId: "s", a2ui: "broken").roots.isEmpty)
    }
}
