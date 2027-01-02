import Foundation

/// タスク、設定、Daily Noteの読み書き。GUIとCLIはこの型だけを使って保存先に触れる。
///
/// 書き込みは、このMacで1つのロックを取ってから「最新のファイルを読む、変える、置き換える」を行う。
/// 外部エディタやクラウドの同期はロックに従わないため、同じ箇所の変更は後から保存した方が残る。
public final class TaskStore: Sendable {
    public enum Destination: Sendable {
        case group(GroupID)
        case parent(String)
    }

    public enum Position: Sendable {
        case last
        case before(String)
        case after(String)
    }

    public struct Edit: Sendable {
        public var title: String?
        public var type: String?
        /// 本文の全体。固定項目とNoteを含む。
        public var body: String?

        public init(title: String? = nil, type: String? = nil, body: String? = nil) {
            self.title = title
            self.type = type
            self.body = body
        }
    }

    public let paths: ToddPaths
    private let index: TaskIndex
    let timeZone: TimeZone
    private let now: @Sendable () -> Date

    public init(paths: ToddPaths, timeZone: TimeZone = .autoupdatingCurrent, now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.paths = paths
        self.timeZone = timeZone
        self.now = now
        index = try TaskIndex(file: paths.index, folder: paths.tasks)
    }

    /// 保存先のフォルダを作る。ファイルの監視を始める前に呼ぶ。
    public func prepare() throws {
        try FileManager.default.createDirectory(at: paths.tasks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.daily, withIntermediateDirectories: true)
    }

    // MARK: 読み取り

    public func snapshot() throws -> TaskSnapshot {
        try index.refresh()
        return try currentSnapshot()
    }

    /// タスクがゴミ箱へ移る途中で、両方の一覧に出ないようにする。
    public func outlineSnapshot() throws -> (TaskSnapshot, [FileProblem], [DeletedTask]) {
        try locked { (try snapshot(), try index.problems(), (try? deletedTasks()) ?? []) }
    }

    private func currentSnapshot() throws -> TaskSnapshot {
        TaskSnapshot(items: try index.allTasks(), configuration: try configuration(), now: now(), timeZone: timeZone)
    }

    public func body(of id: String) throws -> TaskBody { try file(id).body }

    /// 詳細の画面に出す内容
    public struct Content: Equatable, Sendable {
        /// ファイルに書かれているままのfrontmatter
        public let frontmatter: String
        public let body: TaskBody
    }

    public func content(of id: String) throws -> Content {
        guard let text = try Files.readText(paths.taskFile(id)) else { throw Self.missing(id) }
        return Content(frontmatter: TaskFile.frontmatterText(of: text), body: try TaskFile(parsing: text).body)
    }

    public func backlinks(to id: String) throws -> [String] { try index.backlinks(to: id) }

    public func problems() throws -> [FileProblem] {
        try index.refresh()
        return try index.problems()
    }

    public func rebuildIndex() throws { try index.rebuild() }

    // MARK: タスクの変更

    @discardableResult
    public func add(
        title: String, to destination: Destination = .group(.builtIn(.draft)),
        type: String = TypeDefinition.other, workspaces: [TaskWorkspace] = [], body: TaskBody = .template
    ) throws -> TaskItem {
        let title = try Self.validTitle(title)
        try TaskWorkspace.validate(workspaces)
        return try write { snapshot in
            var item = TaskItem(
                id: UUIDv7.generate(at: now()), title: title, type: type, order: "a0",
                workspaces: workspaces, registeredAt: now()
            )
            let siblings = try place(&item, in: destination, snapshot)
            var file = TaskFile(item: item, body: body)
            log("タスクを作成した", in: &file)
            try reorder(&file, among: siblings, at: .last)
            try save(file)
            notify(.created, file, snapshot)
            return item.id
        }
    }

    @discardableResult
    public func edit(_ id: String, _ edit: Edit) throws -> TaskItem {
        let title = try edit.title.map(Self.validTitle)
        return try update(id) { file, _ in
            if let title { file.item.title = title }
            if let type = edit.type { file.item.type = type }
            if let body = edit.body { file.body = TaskBody(body) }
        }
    }

    /// 作業場の記録を変える。
    @discardableResult
    public func editWorkspaces(_ id: String, _ change: (inout [TaskWorkspace]) throws -> Void) throws -> TaskItem {
        try update(id) { file, _ in
            var workspaces = file.item.workspaces
            try change(&workspaces)
            guard workspaces != file.item.workspaces else { return }
            try TaskWorkspace.validate(workspaces)
            file.item.workspaces = workspaces
        }
    }

    /// 作業場を加える。同じリポジトリがあれば、ブランチだけを変える。
    @discardableResult
    public func setWorkspace(_ id: String, repository: String, branch: String?) throws -> TaskItem {
        try editWorkspaces(id) { workspaces in
            guard let index = workspaces.firstIndex(where: { $0.repository == repository }) else {
                return workspaces.append(TaskWorkspace(repository: repository, branch: branch))
            }
            guard let branch, branch != workspaces[index].branch else { return }
            // 記録したworktreeと食い違わないようにする。
            guard workspaces[index].worktree == nil else {
                throw ToddError(.failed, "worktreeを作ったあとは、ブランチを変えられません: \(repository)")
            }
            workspaces[index].branch = branch
        }
    }

    /// 画面で編集したfrontmatterを保存する。`base` は編集を始めたときの内容で、その後にほかで変わった項目は残す。
    @discardableResult
    public func saveFrontmatter(_ id: String, _ text: String, base: String) throws -> TaskItem {
        try update(id) { file, snapshot in
            let old = file.item
            try file.applyFrontmatter(text, base: base)
            let new = file.item
            _ = try Self.validTitle(new.title)
            // 完了の操作と同じ条件を満たさなければ、親と子の状態が食い違う。
            if !old.isDone, new.isDone, snapshot.subtasks(of: id).contains(where: { !$0.isDone }) {
                throw ToddError(.invalidInput, "未完了のサブタスクがあります。「Done」のボタンで完了にしてください")
            }
            if old.isDone, !new.isDone, snapshot.parent(of: old)?.isDone == true {
                throw ToddError(.invalidInput, "親のタスクが完了しています。先に親の完了を取り消してください")
            }
            if new.parent != nil, new.group != nil {
                throw ToddError(.invalidInput, "サブタスクは親と同じグループに入るので、groupは指定できません")
            }
            let known = old.github.compactMap(GitHubLink.normalized)
            for url in new.github.compactMap(GitHubLink.normalized) where !known.contains(where: { GitHubLink.isSame($0, url) }) {
                Self.linkGitHub(url, in: &file)
            }
        }
    }

    // MARK: ログ

    /// ログに1行加える。`from` は、操作が行われた場所。
    @discardableResult
    public func addLog(_ id: String, from: String, _ detail: String) throws -> TaskItem {
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detail.isEmpty, detail.count <= 500 else {
            throw ToddError(.invalidInput, "ログは1文字以上500文字以内で書いてください")
        }
        return try update(id) { file, _ in try file.body.appendLog(entry(from, detail)) }
    }

    private func entry(_ from: String, _ detail: String, at date: Date? = nil) -> LogEntry {
        LogEntry(timestamp: Timestamp.log(date ?? now(), timeZone: timeZone), from: from, detail: detail)
    }

    /// TODDの操作を記録する。本文が壊れていて書けなくても、操作そのものは続ける。
    private func log(_ detail: String, in file: inout TaskFile) { try? file.body.appendLog(entry("TODD", detail)) }

    /// 完了と置き場所の変化を記録する。並べ替えは記録しない。
    private func logTransition(from old: TaskItem, in file: inout TaskFile, _ snapshot: TaskSnapshot) {
        let new = file.item
        if old.isDone != new.isDone {
            log(new.isDone ? "完了にした" : "完了を取り消した", in: &file)
        } else if new.parent != old.parent, let parent = snapshot.parent(of: new) {
            log("「\(parent.title)」のサブタスクにした", in: &file)
        } else if new.parent != old.parent || (!new.isDone && snapshot.group(of: new) != snapshot.group(of: old)) {
            let group = snapshot.group(of: new)
            log("\(snapshot.configuration.groups.first { $0.id == group }?.name ?? group.identifier)に移した", in: &file)
        }
    }

    // MARK: GitHub

    /// タスクで進めるIssueかPRを登録し、Linksにも加える。登録済みなら何もしない。
    @discardableResult
    public func addGitHub(_ id: String, url: String) throws -> TaskItem {
        let url = try Self.validGitHub(url)
        return try update(id) { file, _ in
            guard !file.item.github.contains(where: { GitHubLink.isSame($0, url) }) else { return }
            file.item.github.append(url)
            Self.linkGitHub(url, in: &file)
        }
    }

    /// 新しく登録したIssueかPRを、Linksに加える。オーナーが消したリンクを戻さないように、登録したときにだけ呼ぶ。
    /// 本文が壊れていて書けなくても、登録そのものは続ける。
    private static func linkGitHub(_ url: String, in file: inout TaskFile) {
        guard let label = GitHubLink.label(url), !file.body.referenceLinks.contains(where: { $0.isGitHub(url) }) else { return }
        try? file.body.appendToSection(.links, "- " + TaskBody.link(url: url, title: label))
    }

    /// 登録したIssueとPRのリンクが短い名前のままなら、GitHub上の題名を補う。オーナーが変えた題名には触らない。
    func completeGitHubLinks(_ id: String, title: (String) throws -> String?) throws {
        func links(_ body: TaskBody, _ url: String, _ label: String) -> [TaskBody.ReferenceLink] {
            body.referenceLinks.filter { $0.title == label && $0.isGitHub(url) }
        }
        let current = try file(id)
        let found = try current.item.github.compactMap { entry -> (url: String, label: String, title: String)? in
            guard let url = GitHubLink.normalized(entry), let label = GitHubLink.label(url),
                  !links(current.body, url, label).isEmpty, let title = try title(url) else { return nil }
            return (url, label, title)
        }
        guard !found.isEmpty else { return }
        _ = try update(id) { file, _ in
            for (url, label, title) in found {
                for link in links(file.body, url, label) {
                    // 行に書き足された文を残すため、リンクの部分だけを置き換える。
                    let target = link.url?.absoluteString ?? url
                    let line = link.line.replacing(
                        TaskBody.link(url: target, title: label), with: TaskBody.link(url: target, title: "\(label) \(title)"), maxReplacements: 1
                    )
                    _ = try file.body.replaceLink(link, with: line)
                }
            }
        }
    }

    @discardableResult
    public func removeGitHub(_ id: String, url: String) throws -> TaskItem {
        let url = try Self.validGitHub(url)
        return try update(id) { file, _ in
            guard file.item.github.contains(where: { GitHubLink.isSame($0, url) }) else { throw ToddError(.notFound, "登録されていません: \(url)") }
            file.item.github.removeAll { GitHubLink.isSame($0, url) }
        }
    }

    func editOutputs(_ id: String, _ change: (inout [WorkOutput]) throws -> Void) throws -> TaskItem {
        try update(id) { file, _ in
            var outputs = file.item.outputs
            try change(&outputs)
            file.item.outputs = outputs
        }
    }

    /// ファイルには秒までしか残らないので、そろえる。
    var currentDate: Date { Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)) }

    private static func validGitHub(_ url: String) throws -> String {
        guard let url = GitHubLink.normalized(url) else {
            throw ToddError(.invalidInput, "https://github.com/example/app/pull/12 のような、IssueかPRのURLを指定してください: \(url)")
        }
        return url
    }

    /// 登録したIssueとPRの出来事を、まだ書いていなければLogsに書く。`events` は、1つのIssueかPRの出来事とする。
    ///
    /// 登録がなくても、タスクのブランチから作られたPRなら登録する。
    /// 書いたかどうかはLogsにある出来事のURLで見分けるので、同期しているほかのMacが書いたものとも重ならない。
    func recordEvents(_ id: String, _ events: [ExternalEvent], from: String) throws {
        guard let subject = events.first?.subject else { return }
        _ = try update(id) { file, _ in
            var details = file.body.logs.map(\.detail)
            if !file.item.github.contains(where: { GitHubLink.isSame($0, subject) }) {
                // 前に書いた出来事があるのに登録がなければ、オーナーが外したものなので、登録し直さない。
                guard Self.canRegister(events, to: file.item), !details.contains(where: { $0.contains("](\(subject)#") }) else { return }
                file.item.github.append(subject)
                Self.linkGitHub(subject, in: &file)
            }
            for event in events.sorted(by: { $0.occurredAt < $1.occurredAt }) where !details.contains(where: { $0.contains("](\(event.id))") }) {
                try file.body.insertLog(entry(from, event.detail, at: event.occurredAt))
                details.append(event.detail)
            }
        }
    }

    /// 同じ名前のブランチを前に使った、終わったPRは登録しない。
    static func canRegister(_ events: [ExternalEvent], to item: TaskItem) -> Bool {
        events.contains { $0.isMade(in: item.workspaces) } && events.contains { $0.occurredAt >= item.registeredAt }
    }

    // MARK: Note

    /// 画面で編集したNoteを保存し、保存した位置を返す。
    ///
    /// `base` は編集を始めたときのNoteで、ほかでNoteが増減していても、同じものを探して書き換える。
    /// 途中に `---` があれば、そこから後ろを次のNoteに分け、最後のNoteの位置を返す。
    public func saveNote(_ id: String, _ text: String, base: TaskNote, at index: Int) throws -> Int {
        let parts = try TaskBody.notes(in: text)
        var saved = index
        try editNotes(id) { notes in
            let isSame = { (note: TaskNote) in note.title == base.title && note.isAIGenerated == base.isAIGenerated }
            let target = notes.indices.contains(index) && notes[index] == base ? index
                : notes.firstIndex(of: base)
                ?? (notes.indices.contains(index) && isSame(notes[index]) ? index : notes.firstIndex(where: isSame))
            if let target {
                notes.replaceSubrange(target...target, with: parts)
                saved = target + parts.count - 1
            } else {
                notes += parts
                saved = notes.count - 1
            }
        }
        return saved
    }

    /// オーナーのNoteを末尾に加え、その位置を返す。
    public func addNote(_ id: String) throws -> Int {
        var added = 0
        try editNotes(id) { notes in
            let titles = Set(notes.compactMap(\.title))
            var number = notes.count { !$0.isAIGenerated } + 1
            while titles.contains("Note \(number)") { number += 1 }
            notes.append(TaskNote("# Note \(number)"))
            added = notes.count - 1
        }
        return added
    }

    /// Noteを消す。`note` は画面に出していた内容で、ほかで変わっていれば消さない。
    public func deleteNote(_ id: String, _ note: TaskNote, at index: Int) throws {
        try editNotes(id) { notes in
            guard index > 0 else { throw ToddError(.invalidInput, "先頭のNoteは消せません") }
            guard notes.indices.contains(index), notes[index] == note else {
                throw ToddError(.failed, "Noteがほかで変わっています。内容を確かめてから、もう一度消してください")
            }
            notes.remove(at: index)
        }
    }

    /// `index` のNoteを `destination` の位置へ動かす。先頭のNoteは動かさない。
    public func moveNote(_ id: String, _ note: TaskNote, from index: Int, to destination: Int) throws {
        try editNotes(id) { notes in
            guard index > 0, destination > 0, notes.indices.contains(index), notes.indices.contains(destination), notes[index] == note else {
                throw ToddError(.failed, "Noteを動かせませんでした")
            }
            notes.insert(notes.remove(at: index), at: destination)
        }
    }

    /// AIがNoteを書く。同じ題のNoteがあれば置き換える。
    ///
    /// `ownedByOwner` なら、オーナーのNoteを書き換える。このとき、Noteを新しくは作らない。
    @discardableResult
    public func writeNote(_ id: String, title: String, content: String, ownedByOwner: Bool = false) throws -> TaskItem {
        let title = title.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, title.count <= 100, !title.contains(where: \.isNewline) else {
            throw ToddError(.invalidInput, "Noteの題は、空でない1行で指定してください")
        }
        guard try TaskBody.notes(in: content).count == 1 else {
            throw ToddError(.invalidInput, "Noteの中では「---」を使えません。次のNoteとの区切りになります。線を引くには「***」を使ってください")
        }
        return try editNotes(id) { notes in
            let index = notes.firstIndex { $0.title == title && $0.isAIGenerated != ownedByOwner }
            if ownedByOwner {
                guard let index else { throw ToddError(.notFound, "オーナーのNoteが見つかりません: \(title)") }
                let body = TaskBody.trimmed(content)
                notes[index] = TaskNote(body.hasPrefix("# ") ? body : "# \(title)\n\n\(body)")
                guard !notes[index].isAIGenerated else { throw ToddError(.invalidInput, "オーナーのNoteには \(TaskNote.aiTag) を付けられません") }
            } else {
                let note = TaskNote(aiTitle: title, content: content)
                // 結合文字などで始まる題では、見出しや印として読み戻せない。
                guard note.isAIGenerated, note.title == title else { throw ToddError(.invalidInput, "Noteの題に使えない文字があります: \(title)") }
                if let index { notes[index] = note } else { notes.append(note) }
            }
        }
    }

    /// AIが書いたNoteを消す。
    @discardableResult
    public func deleteAINote(_ id: String, title: String) throws -> TaskItem {
        try editNotes(id) { notes in
            guard let index = notes.firstIndex(where: { $0.title == title && $0.isAIGenerated }) else {
                throw ToddError(.notFound, "AIが書いたNoteが見つかりません: \(title)")
            }
            notes.remove(at: index)
        }
    }

    @discardableResult
    private func editNotes(_ id: String, _ change: (inout [TaskNote]) throws -> Void) throws -> TaskItem {
        try update(id) { file, _ in
            let before = file.body.notes
            var notes = file.body.completeNotes
            try change(&notes)
            if notes != before { file.body.setNotes(notes) }
        }
    }

    /// 保存できなかった編集内容を、このMacのフォルダに残す。
    public func rescue(_ text: String) throws -> URL {
        let url = paths.localRoot.appending(path: "recovered/\(UUIDv7.generate(at: now())).md")
        try Files.write(Data(text.utf8), to: url, temporary: paths.temporary)
        return url
    }

    @discardableResult
    public func setSection(_ id: String, _ section: FixedSection, to content: String, append: Bool = false) throws -> TaskItem {
        try update(id) { file, _ in
            if append {
                try file.body.appendToSection(section, content)
            } else {
                try file.body.setSection(section, to: content)
            }
        }
    }

    /// Statusのうち、1つのリポジトリの行だけを書き換える。同時に動くAIが、互いの行を消さないようにするために使う。
    @discardableResult
    public func setStatus(_ id: String, of repository: String, to content: String) throws -> TaskItem {
        let content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !content.contains(where: \.isNewline) else {
            throw ToddError(.invalidInput, "リポジトリごとのStatusは、空でない1行で書いてください")
        }
        return try update(id) { file, _ in
            let repositories = file.item.workspaces.repositories
            guard repositories.contains(repository) else {
                throw ToddError(.notFound, "このタスクの作業場にないリポジトリです: \(repository)")
            }
            let prefix = "- \(TaskWorkspace.label(of: repository, among: repositories)): "
            var lines = (file.body.section(.status) ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
            if let index = lines.firstIndex(where: { $0.hasPrefix(prefix) }) { lines[index] = prefix + content } else { lines.append(prefix + content) }
            try file.body.setSection(.status, to: lines.joined(separator: "\n"))
        }
    }

    /// リンクを追加する。同じURLがすでにあれば何もしない。
    @discardableResult
    public func addLink(_ id: String, url: String, title: String? = nil) throws -> TaskItem {
        guard let parsed = URL(string: url), parsed.scheme != nil, !url.contains(where: \.isWhitespace) else {
            throw ToddError(.invalidInput, "URLの形式が正しくありません: \(url)")
        }
        let destination = TaskBody.linkDestination(url)
        return try update(id) { file, _ in
            if file.body.section(.links)?.contains("](\(destination))") == true { return }
            try file.body.appendToSection(.links, "- " + TaskBody.link(url: url, title: title ?? url))
        }
    }

    @discardableResult
    public func addLink(_ id: String, toTask target: String) throws -> TaskItem {
        try update(id) { file, snapshot in
            guard id != target, !file.body.referenceLinks.contains(where: { $0.destination == .task(target) }) else { return }
            guard let task = snapshot[target] else { throw Self.missing(target) }
            try file.body.appendToSection(.links, "- " + TaskBody.link(to: target, title: task.title))
        }
    }

    /// リンクのURLと題名を変える。
    @discardableResult
    public func updateLink(_ id: String, _ link: TaskBody.ReferenceLink, url: String, title: String?) throws -> TaskItem {
        guard let parsed = URL(string: url), parsed.scheme != nil, !url.contains(where: \.isWhitespace) else {
            throw ToddError(.invalidInput, "URLの形式が正しくありません: \(url)")
        }
        return try replaceLink(id, link, with: "- " + TaskBody.link(url: url, title: title ?? url))
    }

    @discardableResult
    public func deleteLink(_ id: String, _ link: TaskBody.ReferenceLink) throws -> TaskItem { try replaceLink(id, link, with: nil) }

    private func replaceLink(_ id: String, _ link: TaskBody.ReferenceLink, with line: String?) throws -> TaskItem {
        try update(id) { file, _ in
            guard try file.body.replaceLink(link, with: line) else { throw ToddError(.failed, "リンクがほかで変わっています。もう一度操作してください") }
        }
    }

    @discardableResult
    public func setWaiting(_ id: String, _ waiting: WaitingState?) throws -> TaskItem {
        try update(id) { file, _ in
            if waiting != nil, file.item.isDone { throw ToddError(.failed, "完了したタスクは待ち状態にできません") }
            file.item.waiting = waiting
        }
    }

    @discardableResult
    public func move(_ id: String, to destination: Destination? = nil, at position: Position = .last) throws -> TaskItem {
        try update(id) { file, snapshot in
            let siblings: [TaskItem]
            if let destination {
                if file.item.isDone { throw ToddError(.failed, "完了したタスクは移動できません。先に完了を取り消してください") }
                siblings = try place(&file.item, in: destination, snapshot)
            } else if let parent = snapshot.parent(of: file.item) {
                siblings = snapshot.subtasks(of: parent.id)
            } else {
                if file.item.isDone { throw ToddError(.failed, "完了したタスクは並べ替えられません") }
                siblings = snapshot.openTasks(in: snapshot.group(of: file.item))
            }
            try reorder(&file, among: siblings, at: position)
        }
    }

    /// 完了にする。未完了のサブタスクがあるときは、`includingSubtasks` を指定しなければエラーになる。
    @discardableResult
    public func complete(_ id: String, includingSubtasks: Bool = false) throws -> TaskItem {
        try write { snapshot in
            guard let item = snapshot[id] else { throw Self.missing(id) }
            if item.isDone { return id }
            let open = snapshot.subtasks(of: id).filter { !$0.isDone }
            if !open.isEmpty, !includingSubtasks {
                let titles = open.map { "- \($0.title)" }.joined(separator: "\n")
                throw ToddError(.confirmationRequired, "未完了のサブタスクが\(open.count)件あります\n\(titles)")
            }
            let doneAt = now()
            // 途中で失敗しても「完了した親の下に未完了が残る」状態にならないよう、親を最後に書く。
            for target in open.map(\.id) + [id] {
                var file = try file(target)
                let old = file.item
                file.item.doneAt = doneAt
                file.item.waiting = nil
                logTransition(from: old, in: &file, snapshot)
                try save(file)
                notify(.done, file, snapshot)
            }
            return id
        }
    }

    @discardableResult
    public func reopen(_ id: String) throws -> TaskItem {
        try update(id) { file, snapshot in
            if let parent = snapshot.parent(of: file.item), parent.isDone {
                throw ToddError(.failed, "親のタスクが完了しています。先に親の完了を取り消してください: \(parent.title)")
            }
            file.item.doneAt = nil
        }
    }

    // MARK: 削除と復元

    /// サブタスクとともにゴミ箱へ移す。
    public func delete(_ id: String) throws {
        try locked {
            let snapshot = try snapshot()
            guard snapshot[id] != nil else { throw Self.missing(id) }
            let deletedAt = Timestamp.format(now(), timeZone: timeZone)
            let targets = snapshot.subtasks(of: id).map(\.id) + [id]
            try targets.forEach(checkAttachmentFolders)
            for target in targets {
                var file = try file(target)
                file.frontmatter[node: "deletedAt"] = YAMLMapping.plain(deletedAt)
                try Files.write(Data(try file.serialized().utf8), to: paths.trashFile(target), temporary: paths.temporary)
                try moveAttachments(of: target, from: paths.attachments, to: paths.trashedAttachments)
                try FileManager.default.removeItem(at: paths.taskFile(target))
                notify(.deleted, file, snapshot)
            }
            try index.refresh()
        }
    }

    /// ゴミ箱に置いておく日数。過ぎたものは、アプリが完全に消す。
    public static let trashDays = 7

    public func deletedTasks() throws -> [DeletedTask] {
        try trashedFiles().map { file in
            DeletedTask(item: file.item, deletedAt: file.frontmatter["deletedAt"].flatMap(Timestamp.parse), body: file.body)
        }
        .sorted { $0.id < $1.id }
    }

    /// 削除してから `trashDays` 日たったタスク。
    public func expiredTasks() throws -> [DeletedTask] {
        let limit = now().addingTimeInterval(-Double(Self.trashDays) * 86400)
        return try deletedTasks().filter { $0.deletedAt.map { $0 <= limit } == true }
    }

    /// IDの全体か末尾の文字で、ゴミ箱のタスクを探す。
    public func resolveDeleted(_ reference: String) throws -> TaskItem {
        do {
            return try TaskSnapshot.resolve(reference, in: try deletedTasks().map(\.item))
        } catch let error as ToddError where error.code == .notFound {
            guard (try? snapshot().resolve(reference)) != nil else { throw error }
            throw ToddError(.invalidInput, "ゴミ箱にないタスクは、完全に消せません。先に削除してください: \(reference)")
        }
    }

    /// ゴミ箱のタスクを完全に消す。親がないと戻せないので、ゴミ箱にあるサブタスクも一緒に消す。
    ///
    /// 作業場は片付けないので、画面とCLIからは `ChatRuntime.purge` を使う。
    @discardableResult
    func purge(_ id: String) throws -> [TaskItem] {
        try locked {
            let targets = DeletedTask.family(id, in: try deletedTasks())
            guard !targets.isEmpty else { throw ToddError(.notFound, "ゴミ箱にありません: \(id)") }
            try targets.forEach { try checkAttachmentFolders(of: $0.id) }
            for target in targets {
                // 途中で失敗してもやり直せるように、タスクのファイルを後に消す。
                let attachments = paths.trashedAttachments.appending(path: target.id)
                if FileManager.default.fileExists(atPath: attachments.path) { try FileManager.default.removeItem(at: attachments) }
                try FileManager.default.removeItem(at: paths.trashFile(target.id))
            }
            return targets.map(\.item)
        }
    }

    /// 元に戻す。同時に削除したサブタスクも一緒に戻る。
    @discardableResult
    public func restore(_ reference: String) throws -> TaskItem {
        try write { snapshot in
            let trashed = try trashedFiles()
            let item = try TaskSnapshot.resolve(reference, in: trashed.map(\.item))
            let deletedAt = trashed.first { $0.item.id == item.id }?.frontmatter["deletedAt"]
            if let parent = item.parent {
                guard let parent = snapshot[parent] else {
                    throw ToddError(.failed, "親のタスクがありません。先に親を元に戻してください: \(parent)")
                }
                if parent.isDone, !item.isDone {
                    throw ToddError(.failed, "親のタスクが完了しています。先に親の完了を取り消してください: \(parent.title)")
                }
            }
            let targets = trashed.filter {
                $0.item.id == item.id || ($0.item.parent == item.id && $0.frontmatter["deletedAt"] == deletedAt)
            }
            try targets.forEach { try checkAttachmentFolders(of: $0.item.id) }
            for var file in targets {
                guard snapshot[file.item.id] == nil else {
                    throw ToddError(.failed, "同じIDのタスクがすでにあります: \(file.item.id)")
                }
                file.frontmatter[node: "deletedAt"] = nil
                try save(file)
                try moveAttachments(of: file.item.id, from: paths.trashedAttachments, to: paths.attachments)
                try FileManager.default.removeItem(at: paths.trashFile(file.item.id))
            }
            return item.id
        }
    }

    private func trashedFiles() throws -> [TaskFile] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: paths.trash.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        // 読めないファイルや競合コピーがあっても、ほかのタスクは戻せるようにする。
        return names.filter { $0.hasSuffix(".md") }.compactMap { name in
            guard let text = try? Files.readText(paths.trash.appending(path: name)),
                  let file = try? TaskFile(parsing: text), "\(file.item.id).md" == name
            else { return nil }
            return file
        }
    }

    /// 同期フォルダは別の端末からも書き換えられる。添付のフォルダが別の場所へのリンクに置き換えられていたら、書き込みも移動もしない。
    private func checkAttachmentFolders(of name: String) throws {
        let folders = [paths.attachments, paths.trashedAttachments]
        for url in [paths.trash] + folders + folders.map({ $0.appending(path: name) }) {
            // 属性は、リンクの先ではなくリンクそのものを調べる。
            guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { continue }
            guard type == .typeDirectory else { throw ToddError(.failed, "フォルダが、フォルダではないものに置き換えられています: \(url.path)") }
        }
    }

    /// 移す先に同じタスクのフォルダが残っていれば、中のファイルを加える。
    private func moveAttachments(of id: String, from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let old = source.appending(path: id, directoryHint: .isDirectory), new = destination.appending(path: id, directoryHint: .isDirectory)
        guard manager.fileExists(atPath: old.path) else { return }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        guard manager.fileExists(atPath: new.path) else { return try manager.moveItem(at: old, to: new) }
        for name in try manager.contentsOfDirectory(atPath: old.path) {
            try manager.moveItem(at: old.appending(path: name), to: Attachment.available(name, in: new))
        }
        try manager.removeItem(at: old)
    }

    // MARK: 添付

    /// ファイルをコピーして添付する。本文は変えないので、返されたリンクを呼び出し側で入れる。
    ///
    /// 1つでも添付できなければ、どれも添付しない。
    public func attach(_ files: [URL], to target: Attachment.Target) throws -> [Attachment] {
        let sources = try files.map { file in
            // リンクなら、指している先の内容をコピーする。
            guard let path = Files.realPath(file) else { throw ToddError(.notFound, "ファイルが見つかりません: \(file.path)") }
            let type = try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            guard type != .typeDirectory else {
                throw ToddError(.invalidInput, "フォルダは添付できません。圧縮してから添付してください: \(file.lastPathComponent)")
            }
            guard type == .typeRegular else { throw ToddError(.invalidInput, "ファイルではないため、添付できません: \(file.lastPathComponent)") }
            return (name: try Attachment.fileName(file.lastPathComponent), url: URL(filePath: path))
        }
        return try attach(sources.map(\.name), to: target) { try FileManager.default.copyItem(at: sources[$0].url, to: $1) }
    }

    /// 貼り付けた画像を、日時から名前を付けて添付する。
    public func attach(png: Data, to target: Attachment.Target) throws -> Attachment {
        let time = Timestamp.format(now(), timeZone: timeZone).prefix(19).filter(\.isNumber)
        return try attach(["image-\(time.prefix(8))-\(time.suffix(6)).png"], to: target) { try png.write(to: $1) }[0]
    }

    private func attach(_ names: [String], to target: Attachment.Target, copy: (Int, URL) throws -> Void) throws -> [Attachment] {
        // 大きいファイルのコピーでほかの保存を待たせないように、ロックを取る前に、同期フォルダの外へコピーしておく。
        let manager = FileManager.default
        let draft = paths.temporary.appending(path: UUIDv7.generate(), directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: draft) }
        try manager.createDirectory(at: draft, withIntermediateDirectories: true)
        for index in names.indices { try copy(index, draft.appending(path: "\(index)")) }

        return try locked {
            if case .task(let id) = target, !manager.fileExists(atPath: paths.taskFile(id).path) { throw Self.missing(id) }
            let folder = paths.attachments.appending(path: target.folder, directoryHint: .isDirectory)
            try checkAttachmentFolders(of: target.folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            var added: [Attachment] = []
            do {
                for (index, name) in names.enumerated() {
                    let url = Attachment.available(name, in: folder)
                    try manager.moveItem(at: draft.appending(path: "\(index)"), to: url)
                    added.append(Attachment(url: url, in: target.folder))
                }
            } catch {
                discard(added)
                throw error
            }
            return added
        }
    }

    /// 本文に入れられなかった添付を取り消す。渡すのは、`attach` が返したばかりのものに限る。
    public func discard(_ attachments: [Attachment]) {
        for attachment in attachments { try? FileManager.default.removeItem(at: attachment.url) }
    }

    // MARK: 設定とグループ

    public func configuration() throws -> Configuration {
        try Configuration(try configurationFile())
    }

    private func configurationFile() throws -> YAMLMapping {
        try YAMLMapping(parsing: try Files.readText(paths.config) ?? "")
    }

    public func updateConfiguration(_ change: (inout Configuration) throws -> Void) throws {
        try locked { try changeConfiguration(change) }
    }

    private func changeConfiguration(_ change: (inout Configuration) throws -> Void) throws {
        var yaml = try configurationFile()
        let old = try Configuration(yaml)
        var new = old
        try change(&new)
        guard new != old else { return }
        guard (0...23).contains(new.dayStartHour) else {
            throw ToddError(.invalidInput, "日付の切り替え時刻は0から23で指定してください")
        }
        new.write(to: &yaml, from: old)
        try Files.write(Data(try yaml.serialized().utf8), to: paths.config, temporary: paths.temporary)
    }

    public func enablePlugin(_ id: String, _ isEnabled: Bool) throws {
        try updateConfiguration { $0.plugins[id, default: PluginConfiguration()].enabled = isEnabled }
    }

    /// プラグインの設定を変える。`text` が `nil` なら既定に戻す。
    public func setPlugin(_ plugin: Plugin, _ key: String, to text: String?) throws {
        guard let setting = plugin.manifest.settings?.first(where: { $0.key == key }) else {
            let known = (plugin.manifest.settings ?? []).map(\.key).joined(separator: "、")
            throw ToddError(.notFound, "設定が見つかりません: \(key)(\(known))")
        }
        let text = try text.map { try setting.parse($0).text }
        try updateConfiguration { $0.plugins[plugin.id, default: PluginConfiguration()].settings[key] = text }
    }

    @discardableResult
    public func addGroup(name: String) throws -> GroupDefinition {
        let group = GroupDefinition(id: .custom(UUIDv7.generate(at: now())), name: name.trimmingCharacters(in: .whitespaces))
        try updateConfiguration {
            try Self.validateGroupName(group.name, in: $0)
            $0.groups.append(group)
        }
        return group
    }

    public func renameGroup(_ id: GroupID, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespaces)
        try updateConfiguration { configuration in
            let position = try Self.customGroupPosition(id, in: configuration)
            var others = configuration
            others.groups.remove(at: position)
            try Self.validateGroupName(name, in: others)
            configuration.groups[position].name = name
        }
    }

    /// `target` の直前へ移す。`nil` なら末尾へ移す。組み込みグループも並べ替えられる。
    public func moveGroup(_ id: GroupID, before target: GroupID?) throws {
        try updateConfiguration { configuration in
            guard id != target else { return }
            guard let position = configuration.groups.firstIndex(where: { $0.id == id }) else {
                throw ToddError(.notFound, "グループが見つかりません: \(id.identifier)")
            }
            let group = configuration.groups.remove(at: position)
            guard let target else { return configuration.groups.append(group) }
            guard let destination = configuration.groups.firstIndex(where: { $0.id == target }) else {
                throw ToddError(.notFound, "グループが見つかりません: \(target.identifier)")
            }
            configuration.groups.insert(group, at: destination)
        }
    }

    /// グループを削除し、中のタスクをLaterの末尾へ移す。
    public func deleteGroup(_ id: GroupID) throws {
        try locked {
            _ = try Self.customGroupPosition(id, in: try configuration())
            let snapshot = try snapshot()
            var last = snapshot.openTasks(in: .builtIn(.later)).last?.order
            // 完了したタスクも、完了を取り消したときの戻り先を失わないように書き換える。
            let members = snapshot.allItems.filter { $0.group == id.identifier }.sorted(by: TaskItem.precedes)
            for member in members {
                var file = try file(member.id)
                file.item.group = StoredGroup.later
                file.item.order = OrderKey.between(last, nil) ?? file.item.order
                last = file.item.order
                if !member.isDone { log("グループが削除され、Laterに移した", in: &file) }
                try save(file)
            }
            try changeConfiguration { $0.groups.removeAll { $0.id == id } }
            try index.refresh()
        }
    }

    // MARK: 種類

    public func addType(_ type: TypeDefinition) throws {
        guard TypeDefinition.isValid(id: type.id) else {
            throw ToddError(.invalidInput, "識別子には英小文字、数字、- だけを使ってください")
        }
        let type = try Self.validType(type)
        try updateConfiguration { configuration in
            guard !configuration.types.contains(where: { $0.id == type.id }) else {
                throw ToddError(.invalidInput, "同じ識別子の種類があります: \(type.id)")
            }
            configuration.customTypes.append(type)
        }
    }

    /// 名前とアイコンを変える。
    public func updateType(_ type: TypeDefinition) throws {
        let type = try Self.validType(type)
        try updateConfiguration { $0.customTypes[try Self.customTypePosition(type.id, in: $0)] = type }
    }

    public func deleteType(_ id: String) throws {
        try updateConfiguration { $0.customTypes.remove(at: try Self.customTypePosition(id, in: $0)) }
    }

    private static func validType(_ type: TypeDefinition) throws -> TypeDefinition {
        let name = type.name.trimmingCharacters(in: .whitespaces), icon = type.icon.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: \.isNewline) else {
            throw ToddError(.invalidInput, "種類の名前は空でない1行で指定してください")
        }
        return TypeDefinition(id: type.id, name: name, icon: icon.isEmpty ? "circle" : icon)
    }

    private static func customTypePosition(_ id: String, in configuration: Configuration) throws -> Int {
        guard let position = configuration.customTypes.firstIndex(where: { $0.id == id }) else {
            throw ToddError(.notFound, "追加した種類の中に見つかりません: \(id)")
        }
        return position
    }

    private static func customGroupPosition(_ id: GroupID, in configuration: Configuration) throws -> Int {
        guard case .custom = id else { throw ToddError(.invalidInput, "組み込みのグループは変更できません") }
        guard let position = configuration.groups.firstIndex(where: { $0.id == id }) else {
            throw ToddError(.notFound, "グループが見つかりません: \(id.identifier)")
        }
        return position
    }

    private static func validateGroupName(_ name: String, in configuration: Configuration) throws {
        guard !name.isEmpty, !name.contains(where: \.isNewline) else {
            throw ToddError(.invalidInput, "グループの名前は空でない1行で指定してください")
        }
        guard configuration.group(named: name) == nil else {
            throw ToddError(.invalidInput, "同じ名前のグループがあります: \(name)")
        }
    }

    // MARK: Daily Note

    public func dailyNote(_ date: LocalDate) throws -> String {
        try Files.readText(paths.dailyNote(date)) ?? ""
    }

    public func setDailyNote(_ date: LocalDate, to text: String, append: Bool = false) throws {
        try locked {
            var content = text
            if append {
                let current = try dailyNote(date)
                content = current + (current.isEmpty || current.hasSuffix("\n") ? "" : "\n") + text
            }
            try Files.write(Data(content.utf8), to: paths.dailyNote(date), temporary: paths.temporary)
        }
    }

    // MARK: このMacの状態

    public func selectedTask() throws -> String? {
        try LocalStateFile(localRoot: paths.localRoot).read().selectedTask
    }

    public func selectTask(_ id: String?) throws {
        try LocalStateFile(localRoot: paths.localRoot).update { $0.selectedTask = id }
        ChangeNotification.post()
    }

    /// 完了の画面を開くように、アプリに頼む。
    public func requestCompletion(_ id: String) throws {
        let request = CompletionRequest(task: id, requestedAt: now())
        try LocalStateFile(localRoot: paths.localRoot).update { $0.completion = request }
        ChangeNotification.post()
    }

    /// 頼まれた画面を1度だけ受け取る。アプリが開けないまま古くなったものは、あとから突然開かないように捨てる。
    public func takeCompletionRequest() throws -> String? {
        let file = LocalStateFile(localRoot: paths.localRoot)
        guard try file.read().completion != nil else { return nil }
        var request: CompletionRequest?
        try file.update { (request, $0.completion) = ($0.completion, nil) }
        return request.flatMap { now().timeIntervalSince($0.requestedAt) < 60 ? $0.task : nil }
    }

    // MARK: 内部の処理

    private func locked<Result>(_ body: () throws -> Result) throws -> Result {
        try FileLock.withLock(at: paths.locks.appending(path: "store.lock"), body)
    }

    /// ロックの中で変更し、変更後のタスクを返す。
    private func write(_ change: (TaskSnapshot) throws -> String) throws -> TaskItem {
        try locked {
            let id = try change(try snapshot())
            try index.refresh()
            return try file(id).item
        }
    }

    private func update(_ id: String, _ change: (inout TaskFile, TaskSnapshot) throws -> Void) throws -> TaskItem {
        try write { snapshot in
            var file = try file(id)
            let before = try file.serialized(), old = file.item
            try change(&file, snapshot)
            guard try file.serialized() != before else { return id }
            logTransition(from: old, in: &file, snapshot)
            try save(file)
            for event in Self.events(from: old, to: file.item, snapshot) { notify(event, file, snapshot) }
            return id
        }
    }

    private static func events(from old: TaskItem, to new: TaskItem, _ snapshot: TaskSnapshot) -> [PluginManifest.Event] {
        if old.isDone != new.isDone { return [new.isDone ? .done : .reopened] }
        var events: [PluginManifest.Event] = []
        if new.parent != old.parent || (!new.isDone && snapshot.group(of: new) != snapshot.group(of: old)) { events.append(.moved) }
        if new.waiting != old.waiting { events.append(.waiting) }
        return events
    }

    /// 出来事を、受け取るプラグインに知らせる。知らせは後で行うので、ここでは記録だけする。失敗しても、操作は続ける。
    func notify(_ event: PluginManifest.Event, _ file: TaskFile, _ snapshot: TaskSnapshot) {
        try? PluginRecords.enqueue(event, file, snapshot, paths: paths, now: now())
    }

    /// 起動などの、ファイルを変えない出来事を知らせる。
    func notify(_ event: PluginManifest.Event, task id: String) {
        guard let snapshot = try? snapshot(), let file = try? file(id) else { return }
        notify(event, file, snapshot)
    }

    // MARK: プラグイン

    /// プラグインに渡すタスクの内容
    public func pluginTask(_ id: String) throws -> PluginTask {
        let snapshot = try snapshot()
        return PluginTask(try file(id), snapshot)
    }

    /// タスクのfrontmatterにある、専用キーの名前
    public func dataKeys(of id: String) throws -> Set<String> { Set(try file(id).frontmatter.keys) }

    /// タスクのfrontmatterの値
    public func data(of id: String) throws -> [String: JSONValue] {
        let frontmatter = try file(id).frontmatter
        return Dictionary(uniqueKeysWithValues: frontmatter.keys.compactMap { key in frontmatter[node: key].map { (key, JSONValue($0)) } })
    }

    /// 表示の取得で返された値を、専用キーに書く。値が変わらなければ、ファイルを書かない。
    ///
    /// 取得は長くかかるので、渡したあとに変わったキーは、古い値で戻さないように書かない。
    func applyView(_ data: [String: JSONValue], of plugin: Plugin, to sent: PluginTask) throws {
        let current = try self.data(of: sent.id)
        let frontmatter = data.filter { plugin.dataKeys.contains($0.key) && current[$0.key] == sent.data[$0.key] }
        guard frontmatter.contains(where: { current[$0.key] ?? .null != $0.value.cleaned }) else { return }
        try apply(PluginChange(frontmatter: frontmatter), of: plugin, to: sent.id)
    }

    /// プラグインが返した結果を書く。最新のファイルを読んで、宣言されたキー、Links、Logsだけを変える。
    @discardableResult
    func apply(_ change: PluginChange, of plugin: Plugin, to id: String) throws -> TaskItem {
        try update(id) { file, _ in
            var rejected: [String] = []
            for (key, value) in (change.frontmatter ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard plugin.dataKeys.contains(key) else {
                    rejected.append(TimelineStore.singleLine(key, limit: 64))
                    continue
                }
                let node = try value.node()
                // 変わらないキーは、書かれたままの形を残す。
                if file.frontmatter[node: key].map(JSONValue.init) != value.cleaned { file.frontmatter[node: key] = node }
            }
            for link in (change.links ?? []).prefix(20) {
                guard let url = URL(string: link.url), ExternalLink.isAllowed(url) else { continue }
                if file.body.section(.links)?.contains("](\(TaskBody.linkDestination(url.absoluteString)))") == true { continue }
                let title = TimelineStore.singleLine(link.title ?? "", limit: 300)
                try file.body.appendToSection(.links, "- " + TaskBody.link(url: url.absoluteString, title: title.isEmpty ? url.absoluteString : title))
            }
            var logs = (change.logs ?? []).prefix(10).map { TimelineStore.singleLine($0, limit: 500) }.filter { !$0.isEmpty }
            if !rejected.isEmpty { logs.append("宣言していないキーは書かなかった: \(rejected.joined(separator: "、"))") }
            for text in logs { try file.body.appendLog(entry(plugin.name, text)) }
        }
    }

    private func file(_ id: String) throws -> TaskFile {
        guard let text = try Files.readText(paths.taskFile(id)) else { throw Self.missing(id) }
        return try TaskFile(parsing: text)
    }

    private func save(_ file: TaskFile) throws {
        try Files.write(Data(try file.serialized().utf8), to: paths.taskFile(file.item.id), temporary: paths.temporary)
    }

    /// 置き場所に合わせてメタ情報を変え、そこにあるほかのタスクを返す。
    private func place(_ item: inout TaskItem, in destination: Destination, _ snapshot: TaskSnapshot) throws -> [TaskItem] {
        switch destination {
        case .group(let group):
            item.parent = nil
            item.scheduledOn = snapshot.date(of: group)
            switch group {
            case .builtIn(.done): throw ToddError(.invalidInput, "Doneには移動できません。完了の操作を使ってください")
            case .builtIn(.draft): item.group = StoredGroup.draft
            case .builtIn(.today), .builtIn(.tomorrow): item.group = StoredGroup.scheduled
            case .builtIn(.later): item.group = StoredGroup.later
            case .custom(let id): item.group = id
            }
            return snapshot.openTasks(in: group)
        case .parent(let id):
            guard let parent = snapshot[id] else { throw Self.missing(id) }
            guard parent.id != item.id else { throw ToddError(.invalidInput, "自分自身のサブタスクにはできません") }
            guard parent.parent == nil else { throw ToddError(.invalidInput, "サブタスクの下にサブタスクは作れません") }
            guard !parent.isDone else { throw ToddError(.failed, "完了したタスクにはサブタスクを追加できません") }
            guard snapshot.subtasks(of: item.id).isEmpty else {
                throw ToddError(.invalidInput, "サブタスクを持つタスクは、サブタスクにできません")
            }
            item.parent = parent.id
            item.group = nil
            item.scheduledOn = nil
            return snapshot.subtasks(of: parent.id)
        }
    }

    /// 並び順を決める。間に入る値を作れないときだけ、並び全体の値を振り直す。
    private func reorder(_ file: inout TaskFile, among siblings: [TaskItem], at position: Position) throws {
        let id = file.item.id
        let others = siblings.filter { $0.id != id }
        func find(_ target: String) throws -> Int {
            guard target != id, let found = others.firstIndex(where: { $0.id == target }) else {
                throw ToddError(.invalidInput, "移動先の基準にするタスクが、同じグループまたは同じ親の中にありません: \(target)")
            }
            return found
        }
        let slot = switch position {
        case .last: others.count
        case .before(let target): try find(target)
        case .after(let target): try find(target) + 1
        }
        let lower = slot > 0 ? others[slot - 1].order : nil
        let upper = slot < others.count ? others[slot].order : nil
        if let order = OrderKey.between(lower, upper) {
            file.item.order = order
            return
        }
        var last: String?
        for place in 0...others.count {
            last = OrderKey.between(last, nil)
            if place == slot {
                file.item.order = last!
            } else {
                var other = try self.file(others[place < slot ? place : place - 1].id)
                other.item.order = last!
                try save(other)
            }
        }
    }

    private static func validTitle(_ title: String) throws -> String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !title.contains(where: \.isNewline) else {
            throw ToddError(.invalidInput, "タイトルは空でない1行で指定してください")
        }
        return title
    }

    private static func missing(_ id: String) -> ToddError {
        ToddError(.notFound, "タスクが見つかりません: \(id)")
    }
}
