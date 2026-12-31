import Foundation
import Testing
@testable import ToddCore

@Suite struct UUIDv7Tests {
    @Test func containsTimestampAndSortsByTime() {
        let early = UUIDv7.generate(at: Date(timeIntervalSince1970: 1_765_000_000))
        let late = UUIDv7.generate(at: Date(timeIntervalSince1970: 1_765_000_000.001))
        #expect(UUIDv7.isValid(early))
        #expect(early < late)
        #expect(UInt64(early.replacing("-", with: "").prefix(12), radix: 16) == 1_765_000_000_000)
    }

    @Test func rejectsOtherVersions() {
        #expect(!UUIDv7.isValid("0193b2c4-7a10-4c3e-9f52-3d1e8a6b4c07"))
        #expect(!UUIDv7.isValid("../../etc/passwd"))
    }
}

@Suite struct LocalDateTests {
    @Test func parsesOnlyRealDates() {
        #expect(LocalDate("2026-12-12")?.description == "2026-12-12")
        #expect(LocalDate("2026-02-30") == nil)
        #expect(LocalDate("2026-1-1") == nil)
    }

    @Test func addsDaysAcrossYears() {
        #expect(LocalDate("2026-12-31")!.adding(days: 1).description == "2027-01-01")
        #expect(LocalDate("2028-03-01")!.adding(days: -1).description == "2028-02-29")
    }

    @Test(arguments: [("2026-12-13T03:59:59+09:00", "2026-12-12"), ("2026-12-13T04:00:00+09:00", "2026-12-13")])
    func dayChangesAtConfiguredHour(time: String, day: String) {
        let boundary = DayBoundary(startHour: 4, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        #expect(boundary.day(of: Timestamp.parse(time)!).description == day)
    }
}

@Suite struct OrderKeyTests {
    @Test func knownValues() {
        #expect(OrderKey.between(nil, nil) == "a0")
        #expect(OrderKey.between("a0", nil) == "a1")
        #expect(OrderKey.between(nil, "a0") == "Zz")
        #expect(OrderKey.between("a0", "a1") == "a0V")
        #expect(OrderKey.between("az", nil) == "b00")
        #expect(OrderKey.between("a1", "a1") == nil)
        #expect(OrderKey.between("a2", "a1") == nil)
        #expect(OrderKey.between("これは不正", nil) == nil)
    }

    /// 無作為な位置への挿入を繰り返しても、常に並び順が保たれる。
    @Test func randomInsertionsStaySorted() throws {
        var generator = SeededGenerator(state: 42)
        var keys: [String] = []
        for _ in 0..<3000 {
            let slot = Int.random(in: 0...keys.count, using: &generator)
            let key = try #require(OrderKey.between(slot > 0 ? keys[slot - 1] : nil, slot < keys.count ? keys[slot] : nil))
            #expect(OrderKey.isValid(key))
            if slot > 0 { #expect(OrderKey.precedes(keys[slot - 1], key)) }
            if slot < keys.count { #expect(OrderKey.precedes(key, keys[slot])) }
            keys.insert(key, at: slot)
        }
    }

    @Test(arguments: [true, false]) func repeatedInsertionAtOneEnd(front: Bool) throws {
        var key = "a0"
        for _ in 0..<5000 {
            let next = try #require(front ? OrderKey.between(nil, key) : OrderKey.between(key, nil))
            #expect(front ? OrderKey.precedes(next, key) : OrderKey.precedes(key, next))
            key = next
        }
        #expect(key.utf8.count <= 5)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@Suite struct TaskBodyTests {
    let text = """
        ## Context
        経緯
        ## Goal
        ## Logs
        | Timestamp | From | Detail |
        |---|---|---|
        | 2026-12-12 10:00 | TODD | 着手 |

        ---

        # Note
        Note
        ---
        # Plan
        #ai-generated

        ## Context
        Noteの中の見出し
        """

    @Test func readsSectionsAndNotes() {
        let body = TaskBody(text)
        #expect(body.section(.context) == "経緯")
        #expect(body.section(.goal) == "")
        #expect(body.section(.links) == nil)
        #expect(body.logs == [LogEntry(timestamp: "2026-12-12 10:00", from: "TODD", detail: "着手")])
        #expect(body.notes.map(\.title) == ["Note", "Plan"])
        #expect(body.notes.map(\.isAIGenerated) == [false, true])
        #expect(body.notes[1].text.hasSuffix("## Context\nNoteの中の見出し"))
    }

    @Test func templateMatchesTheDocumentedFormat() {
        #expect(TaskBody.template.text == "## Context\n## Goal\n## Links\n## Status\n## Next Action\n## Logs\n\n---\n# Note\n")
        #expect(TaskBody.template.notes == [.first] && !TaskNote.first.hasContent)
        #expect(TaskBody("## Goal\n").completeNotes == [.first])
    }

    @Test func replacingSectionKeepsEverythingElse() throws {
        var body = TaskBody(text)
        try body.setSection(.goal, to: "動く\n")
        #expect(body.text == text.replacing("## Goal\n", with: "## Goal\n動く\n\n"))
    }

    @Test func insertsMissingSectionInOrder() throws {
        var body = TaskBody(text)
        try body.setSection(.links, to: "- https://example.com")
        #expect(body.section(.links) == "- https://example.com")
        #expect(body.section(.goal) == "")
        #expect(body.text.contains("- https://example.com\n\n## Logs"))
        #expect(body.notes == TaskBody(text).notes)
    }

    @Test func appendsLogsAsATable() throws {
        var body = TaskBody.template
        let entries = [
            LogEntry(timestamp: "2026-12-31 15:47", from: "TODD", detail: "a | b \\ c"),
            LogEntry(timestamp: "2026-12-31 15:48", from: "GitHub", detail: "1行目\n2行目"),
        ]
        for entry in entries { try body.appendLog(entry) }
        #expect(body.section(.logs)?.hasPrefix("| Timestamp | From | Detail |\n|---|---|---|\n| 2026-12-31 15:47 | TODD | a \\| b") == true)
        #expect(body.logs.map(\.detail) == ["a | b \\ c", "1行目 2行目"])
        #expect(body.notes == [.first])
    }

    @Test func ignoresMarkersInsideCodeBlocks() throws {
        var body = TaskBody.template
        try body.setSection(.context, to: "```yaml\n---\n## Goal\n```\n終わり")
        #expect(body.section(.context) == "```yaml\n---\n## Goal\n```\n終わり")
        #expect(body.section(.goal) == "")
        body.setNotes([TaskNote("# Note\n~~~\n---\n~~~")])
        #expect(body.notes.count == 1)
    }

    @Test(arguments: ["前\n---\n後", "## Goal\n上書き", "```\n閉じない"])
    func rejectsContentThatBreaksStructure(content: String) {
        var body = TaskBody.template
        #expect(throws: ToddError.self) { try body.setSection(.context, to: content) }
        #expect(throws: ToddError.self) { try body.setSection(.goal, to: "1行目\n2行目") }
        #expect(body == .template)
    }

    /// 検査したときと、ファイルを読み直したときで、区切りの数が変わらない。
    @Test(arguments: ["\r", "\r\n", "\r\r\n"])
    func carriageReturnsCannotHideSeparators(newline: String) throws {
        let content = ["前", "---", "# 偽"].joined(separator: newline)
        var body = TaskBody.template
        #expect(throws: ToddError.self) { try body.setSection(.context, to: content) }
        #expect(try TaskBody.notes(in: content).count == 2)
        body.setNotes([TaskNote(content)])
        #expect(!body.text.unicodeScalars.contains("\r"))
    }

    @Test func rewritingNotesKeepsTheFixedPart() {
        var body = TaskBody(text)
        body.setNotes([TaskNote("# Note\n\n変えた"), TaskNote(aiTitle: "Plan", content: "#ai-generated\n\n# Plan\n\n1. 書く")])
        #expect(body.text == text.components(separatedBy: "---\n\n# Note")[0] + "---\n# Note\n\n変えた\n\n---\n# Plan\n#ai-generated\n\n1. 書く\n")
        #expect(TaskNote(aiTitle: "Plan", content: "# Plan\n#ai-generated\n本文") == TaskNote(aiTitle: "Plan", content: "本文"))
        // 印は、見出しのすぐ下にあるものだけを数える。
        #expect(!TaskNote("# Note\n本文\n#ai-generated").isAIGenerated && !TaskNote("#ai-generated").isAIGenerated)
        var plain = TaskBody("本文")
        plain.setNotes([.first])
        #expect(plain.text == "本文\n\n---\n# Note\n")
    }

    @Test func linkLabelsFollowTitles() {
        let id = "0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07"
        let body = TaskBody("[[\(id)|古い]] [[\(id)]] [[Note]]")
        #expect(body.updatingLinkLabels { _ in "新[1]" }.text == "[[\(id)|新 1]] [[\(id)|新 1]] [[Note]]")
        #expect(body.updatingLinkLabels { _ in nil } == body)
    }

    @Test func readsAndEditsReferenceLinks() throws {
        var body = TaskBody.template
        try body.setSection(.links, to: "- [資料\\[1\\]](https://example.com/a_%28b%29)\n- 文字だけ\n- [相対](a.md)\n- https://example.com/b")
        #expect(body.referenceLinks.map(\.title) == ["資料[1]", "https://example.com/b"])
        #expect(body.referenceLinks.map(\.url?.absoluteString) == ["https://example.com/a_%28b%29", "https://example.com/b"])
        let links = body.referenceLinks
        #expect(try body.replaceLink(links[1], with: "- [B](https://example.com/b)"))
        #expect(try body.replaceLink(links[0], with: nil))
        #expect(try !body.replaceLink(links[0], with: nil))
        #expect(body.section(.links) == "- 文字だけ\n- [相対](a.md)\n- [B](https://example.com/b)")
    }

    @Test func findsTaskLinks() {
        let id = "0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07"
        #expect(TaskBody("[[\(id)|UI]] と [[\(id)]] と [[Note]]").linkedTaskIDs == [id])
    }
}

@Suite struct TaskFileTests {
    let source = """
        ---
        id: 0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07
        title: "123"
        custom:
          nested: [1, 2]
        type: coding
        group: scheduled
        scheduledOn: 2026-12-12
        order: a0V
        registeredAt: 2026-12-11T10:30:00+09:00
        ---
        ## Context
        本文
        """

    @Test func readsAndKeepsUnknownKeys() throws {
        var file = try TaskFile(parsing: source)
        #expect(file.item.title == "123")
        #expect(file.item.scheduledOn == LocalDate("2026-12-12"))
        file.item.waiting = .ai
        file.item.scheduledOn = nil
        let text = try file.serialized()
        #expect(text.contains("custom:"))
        #expect(text.contains("nested:"))
        #expect(text.contains("registeredAt: 2026-12-11T10:30:00+09:00\n"))
        #expect(!text.contains("scheduledOn"))
        #expect(text.hasSuffix("---\n## Context\n本文"))
        #expect(try TaskFile(parsing: text).item == file.item)
    }

    @Test func writesIDsWithoutQuotes() throws {
        var file = try TaskFile(parsing: source)
        file.item.parent = file.item.id
        #expect(try file.serialized().contains("\nparent: \(file.item.id)\n"))
    }

    @Test(arguments: [
        "true", "null", "~", "2026-12-12", "12:30", "1e3", "0x1F", "- 項目", "a: b", "# 見出し", "\"引用\"", "'",
        "絵文字🎉と「括弧」", "[リンク](url)", "*強調*", "&anchor", "!tag", "%", "@name", "末尾:", "? 質問", "| 縦棒", "{a}", "\\n",
    ])
    func titlesSurviveRoundTrip(title: String) throws {
        var file = try TaskFile(parsing: source)
        file.item.title = title
        #expect(try TaskFile(parsing: file.serialized()).item.title == title)
    }

    @Test func appliesOnlyTheChangedFrontmatter() throws {
        var file = try TaskFile(parsing: source)
        let base = TaskFile.frontmatterText(of: source)
        #expect(base.hasPrefix("id: ") && base.contains("nested: [1, 2]"))
        // 編集している間に、ほかで待ち状態が変わった。
        file.item.waiting = .ai
        try file.applyFrontmatter(base.replacing("type: coding", with: "type: review\nnote: 追加"), base: base)
        #expect(file.item.type == "review" && file.item.waiting == .ai && file.frontmatter["note"] == "追加")
        let url = "https://github.com/o/r/pull/1"
        try file.applyFrontmatter(base + "\ngithub:\n- \(url)", base: base)
        #expect(file.item.github == [url])
        file.item.github.append(url + "2")
        #expect(try TaskFile(parsing: file.serialized()).item.github == [url, url + "2"])
        let before = try file.serialized()
        for (old, new) in [
            ("type: coding", "github: [https://example.com/]"),
            ("order: a0V", "order: a1"), ("id: 0193b2c4", "id: 0193b2c5"), ("registeredAt: 2026", "registeredAt: 2025"),
            ("scheduledOn: 2026-12-12", "scheduledOn: 明日"), ("scheduledOn: 2026-12-12\n", ""), ("type: coding", "parent: x"), ("type: coding", "[")
        ] {
            #expect(throws: ToddError.self) { try file.applyFrontmatter(base.replacing(old, with: new), base: base) }
        }
        #expect(try file.serialized() == before)
    }

    @Test func acceptsWindowsLineEndingsAndBOM() throws {
        let file = try TaskFile(parsing: "\u{FEFF}" + source.replacing("\n", with: "\r\n"))
        #expect(file.item.type == "coding")
        #expect(file.body.section(.context) == "本文")
    }

    @Test(arguments: ["本文だけ", "---\ntitle: x\n---\n", "---\nid: a\ntitle: x\n---\n", "---\n[\n---\n"])
    func rejectsInvalidFiles(text: String) {
        #expect(throws: ToddError.self) { try TaskFile(parsing: text) }
    }
}
