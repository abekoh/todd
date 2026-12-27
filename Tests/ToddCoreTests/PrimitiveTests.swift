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
        ## 背景
        経緯
        ## ゴール
        ## ログ
        - 着手

        ---

        メモ
        ---
        ## 背景
        メモの中の見出し
        """

    @Test func readsSectionsAndMemo() {
        let body = TaskBody(text)
        #expect(body.section(.background) == "経緯")
        #expect(body.section(.goal) == "")
        #expect(body.section(.links) == nil)
        #expect(body.section(.log) == "- 着手")
        #expect(body.memo == "メモ\n---\n## 背景\nメモの中の見出し")
    }

    @Test func replacingSectionKeepsEverythingElse() throws {
        var body = TaskBody(text)
        try body.setSection(.goal, to: "動く\n")
        #expect(body.text == text.replacing("## ゴール\n", with: "## ゴール\n動く\n\n"))
    }

    @Test func insertsMissingSectionInOrder() throws {
        var body = TaskBody(text)
        try body.setSection(.links, to: "- https://example.com")
        #expect(body.section(.links) == "- https://example.com")
        #expect(body.section(.goal) == "")
        #expect(body.text.contains("- https://example.com\n\n## ログ"))
        #expect(body.memo == TaskBody(text).memo)
    }

    @Test func appendsToSection() throws {
        var body = TaskBody.template
        try body.appendToSection(.log, "- 1")
        try body.appendToSection(.log, "- 2")
        #expect(body.section(.log) == "- 1\n- 2")
        #expect(body.memo == "")
    }

    @Test func ignoresMarkersInsideCodeBlocks() throws {
        var body = TaskBody.template
        try body.setSection(.log, to: "```yaml\n---\n## ゴール\n```\n終わり")
        #expect(body.section(.log) == "```yaml\n---\n## ゴール\n```\n終わり")
        #expect(body.section(.goal) == "")
        #expect(body.memo == "")
    }

    @Test(arguments: ["前\n---\n後", "## ゴール\n上書き", "```\n閉じない"])
    func rejectsContentThatBreaksStructure(content: String) {
        var body = TaskBody.template
        #expect(throws: ToddError.self) { try body.setSection(.log, to: content) }
        #expect(body == .template)
    }

    @Test func mergesChangesToDifferentParts() throws {
        var base = TaskBody.template
        try base.setSection(.goal, to: "元")
        var mine = base, theirs = base
        mine.setMemo("自分のメモ")
        try mine.setSection(.goal, to: "自分")
        try theirs.setSection(.goal, to: "相手")
        try theirs.setSection(.situation, to: "AIが更新")
        let merged = mine.merging(theirs, base: base)
        #expect(merged.memo == "自分のメモ")
        #expect(merged.section(.goal) == "自分")
        #expect(merged.section(.situation) == "AIが更新")
        #expect(base.merging(theirs, base: base) == theirs)
        #expect(mine.merging(base, base: base) == mine)
    }

    @Test func fixedPartEndsAfterSeparator() throws {
        #expect(TaskBody.template.fixedPartLength == TaskBody.template.text.utf16.count - 1)
        #expect(TaskBody("本文だけ").fixedPartLength == nil)
        #expect(TaskBody("## ログ\n---").fixedPartLength == nil)
        #expect(TaskBody("## ログ\n🎉\n---\nメモ").fixedPartLength == 13)
    }

    @Test func linkLabelsFollowTitles() {
        let id = "0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07"
        let body = TaskBody("[[\(id)|古い]] [[\(id)]] [[メモ]]")
        #expect(body.updatingLinkLabels { _ in "新[1]" }.text == "[[\(id)|新 1]] [[\(id)|新 1]] [[メモ]]")
        #expect(body.updatingLinkLabels { _ in nil } == body)
    }

    @Test func readsReferenceLinks() throws {
        var body = TaskBody.template
        try body.setSection(.links, to: "- [資料\\[1\\]](https://example.com/a_%28b%29)\n- 文字だけ\n- [相対](a.md)")
        #expect(body.referenceLinks.map(\.title) == ["資料[1]"])
        #expect(body.referenceLinks.map(\.url.absoluteString) == ["https://example.com/a_%28b%29"])
    }

    @Test func findsTaskLinks() {
        let id = "0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07"
        #expect(TaskBody("[[\(id)|UI]] と [[\(id)]] と [[メモ]]").linkedTaskIDs == [id])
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
        ## 背景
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
        #expect(text.hasSuffix("---\n## 背景\n本文"))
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

    @Test func acceptsWindowsLineEndingsAndBOM() throws {
        let file = try TaskFile(parsing: "\u{FEFF}" + source.replacing("\n", with: "\r\n"))
        #expect(file.item.type == "coding")
        #expect(file.body.section(.background) == "本文")
    }

    @Test(arguments: ["本文だけ", "---\ntitle: x\n---\n", "---\nid: a\ntitle: x\n---\n", "---\n[\n---\n"])
    func rejectsInvalidFiles(text: String) {
        #expect(throws: ToddError.self) { try TaskFile(parsing: text) }
    }
}
