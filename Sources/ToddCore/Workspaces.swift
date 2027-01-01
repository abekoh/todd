import Foundation

/// このMacにある作業場。
public struct Workspace: Codable, Equatable, Sendable {
    public let path: String
    /// worktreeのもとの、ghqのリポジトリの名前。リポジトリを使わないフォルダなら `nil`。
    public let repository: String?
}

/// 作業場の作成と片付け。GUIとCLIの両方が使う。
///
/// 場所はタスクのfrontmatterにあり、別の端末やチャットのAIからも書き換えられる。別の場所でAIやGitのhookが動かないように、
/// worktreeは、ghqのリポジトリに登録された本物だけを使い、フォルダは、決まった場所の直下だけを使う。
public struct Workspaces: Sendable {
    private let tasks: TaskStore
    private let environment: [String: String]
    private var paths: ToddPaths { tasks.paths }
    private var repositories: GhqRepositories { GhqRepositories(paths: paths, environment: environment) }

    public init(tasks: TaskStore, environment: [String: String]) {
        self.tasks = tasks
        self.environment = environment
    }

    // MARK: 一覧

    /// タスクのIDごとの、このMacにある作業場。短い間隔で呼ぶので、外部のコマンドは使わない。
    public func all() throws -> [String: [Workspace]] {
        var result: [String: [Workspace]] = [:]
        for item in try tasks.snapshot().allItems {
            let local = local(item)
            if !local.isEmpty { result[item.id] = local }
        }
        return result
    }

    private func local(_ item: TaskItem) -> [Workspace] {
        var result: [Workspace] = item.workspaces.compactMap { entry in
            if let repository = entry.repository {
                guard let worktree = entry.worktree.flatMap({ repositories.worktree(at: $0, of: repository) }) else { return nil }
                return Workspace(path: worktree.path, repository: repository)
            }
            guard let folder = entry.folder.map(LocalPath.expand), isWorkFolder(folder, of: item.id) else { return nil }
            return Workspace(path: folder, repository: nil)
        }
        let legacy = paths.legacyWorkFolder(item.id).path
        if !item.workspaces.contains(where: { $0.folder != nil }), isWorkFolder(legacy, of: item.id) {
            result.append(Workspace(path: legacy, repository: nil))
        }
        return result
    }

    // MARK: 作成

    /// 作業場がなければ作り、タスクに記録する。`notice` は、作れたがオーナーに知らせたいこと。
    func prepare(_ task: String, repository: String?) throws -> (workspace: Workspace, notice: String?) {
        let (workspace, notice) = try make(task, repository: repository)
        // 続きから使う作業場にも、以前の版が作ったものにも置く。
        let isMarked = try WorkMarker(task: task, repository: repository).write(to: workspace.path)
        let warning = isMarked ? nil : "\(LocalPath.abbreviate(workspace.path)) に、TODDのものではない \(WorkMarker.name) があります。この作業場で自分で開いたAIの状況は届きません。"
        return (workspace, [notice, warning].compactMap(\.self).joined(separator: "\n").nonEmpty)
    }

    /// `.todd` が指すタスクに、その場所が作業場として記録されていれば返す。
    func confirmed(_ marker: WorkMarker, at folder: String) throws -> Workspace? {
        try tasks.snapshot()[marker.task].flatMap { matches(marker, at: folder, $0) }
    }

    private func matches(_ marker: WorkMarker, at folder: String, _ item: TaskItem) -> Workspace? {
        local(item).first { $0.repository == marker.repository && LocalPath.canonical($0.path) == folder }
    }

    /// フォルダを含む作業場のタスク。`.todd` は誰でも置けるので、タスクの記録と合うものだけを返す。
    public func owners(of folders: [String]) throws -> [String: TaskItem] {
        let snapshot = try tasks.snapshot()
        var result: [String: TaskItem] = [:]
        for folder in folders {
            guard let found = WorkMarker.find(from: folder), let item = snapshot[found.marker.task],
                  matches(found.marker, at: found.folder, item) != nil else { continue }
            result[folder] = item
        }
        return result
    }

    private func make(_ task: String, repository: String?) throws -> (workspace: Workspace, notice: String?) {
        let snapshot = try tasks.snapshot()
        guard let item = snapshot[task] else { throw ToddError(.notFound, "タスクが見つかりません") }
        guard let repository else { return (Workspace(path: try prepareFolder(item, today: snapshot.today), repository: nil), nil) }

        guard TaskWorkspace.isValid(repository: repository), let main = try repositories.all()[repository] else {
            throw ToddError(.confirmationRequired, "このMacのghqにないリポジトリです。Startの画面から取得してください: \(repository)")
        }
        let entry = item.workspaces[repository: repository]
        if let worktree = entry?.worktree.flatMap({ repositories.worktree(at: $0, of: repository) }), worktree.repository == main {
            if let other = try owner(of: worktree.path, besides: task) {
                throw ToddError(.failed, "このworktreeは、別のタスク「\(other)」が使っています: \(worktree.path)")
            }
            return (Workspace(path: worktree.path, repository: repository), nil)
        }
        let branch = entry?.branch ?? TaskWorkspace.standardBranch(for: task)
        guard TaskWorkspace.isValid(branch: branch) else { throw ToddError(.invalidInput, "ブランチの名前に使えない文字があります: \(branch)") }
        if let other = snapshot.allItems.first(where: { other in
            other.id != task && other.workspaces.contains { $0.repository == repository && $0.branch == branch && $0.worktree != nil }
        }) {
            throw ToddError(.failed, "ブランチ \(branch) は、別のタスク「\(other.title)」が使っています。別の名前にしてください")
        }
        let (path, notice) = try addWorktree(of: main, repository, branch)
        try tasks.editWorkspaces(task) { workspaces in
            let index = workspaces.firstIndex { $0.repository == repository } ?? workspaces.endIndex
            if index == workspaces.endIndex { workspaces.append(TaskWorkspace(repository: repository)) }
            workspaces[index].branch = branch
            workspaces[index].worktree = LocalPath.abbreviate(path)
        }
        return (Workspace(path: path, repository: repository), notice)
    }

    /// 同じworktreeを記録している、ほかのタスクの題名
    private func owner(of path: String, besides task: String) throws -> String? {
        try tasks.snapshot().allItems.first { item in item.id != task && local(item).contains { $0.path == path } }?.title
    }

    /// `ghq` にも確かめた、タスクのworktree。
    func verified(_ task: String) throws -> [Workspace] {
        let worktrees = try all()[task]?.filter { $0.repository != nil } ?? []
        guard !worktrees.isEmpty else { return [] }
        let known = try repositories.all()
        return worktrees.filter { $0.repository.flatMap { known[$0] } == LinkedWorktree($0.path)?.repository }
    }

    /// Grillで読ませる場所。もとのリポジトリと、このMacにあるworktreeとフォルダ。
    ///
    /// 登録がないサブタスクでは、親のものを使う。作業を始めるときに、親と同じリポジトリを初めに選ぶためである。
    func references(_ task: String) throws -> [Workspace] {
        guard let item = try registered(task) else { return [] }
        let folders = local(item).filter { $0.repository == nil }
        guard !item.workspaces.repositories.isEmpty else { return folders }
        let known = try repositories.all(), worktrees = try verified(item.id)
        return item.workspaces.repositories.flatMap { name in
            (known[name].map { [Workspace(path: $0, repository: name)] } ?? []) + worktrees.filter { $0.repository == name }
        } + folders
    }

    /// 作業する場所が決まっておらず、選べるリポジトリがあるか。登録済みでこのMacにないだけなら、`false` になる。
    func needsLocating(_ task: String) throws -> Bool {
        guard let item = try registered(task), item.workspaces.isEmpty, local(item).isEmpty else { return false }
        return try !repositories.all().isEmpty
    }

    /// 場所の登録を見るタスク。登録がないサブタスクでは親になる。
    private func registered(_ task: String) throws -> TaskItem? {
        let snapshot = try tasks.snapshot(), item = snapshot[task]
        guard item?.workspaces.isEmpty == true, let parent = item?.parent.flatMap({ snapshot[$0] }) else { return item }
        return parent
    }

    private func addWorktree(of main: String, _ repository: String, _ branch: String) throws -> (path: String, notice: String?) {
        let git = Git(folder: main, environment: environment)
        // 手作業で消されたworktreeの登録が残っていると、同じブランチを使えない。
        try git.run("worktree", "prune")
        // 先頭は、もとのリポジトリ自身である。
        for (index, block) in try git.run("worktree", "list", "--porcelain").components(separatedBy: "\n\n").enumerated() {
            let lines = block.components(separatedBy: "\n")
            guard lines.contains("branch refs/heads/\(branch)"), let path = lines.first?.dropFirst("worktree ".count) else { continue }
            guard index > 0, let worktree = LinkedWorktree(String(path)), worktree.repository == main else {
                throw ToddError(.failed, "ブランチ \(branch) は、もとのリポジトリで使用中です: \(main)")
            }
            return (worktree.path, nil)
        }

        let path = paths.worktrees.appending(path: "\(repository)/\(branch.replacing("/", with: "-"))").path
        func added(_ notice: String? = nil) throws -> (String, String?) {
            guard let worktree = LinkedWorktree(path), worktree.repository == main else {
                throw ToddError(.failed, "作ったworktreeを確かめられません: \(path)")
            }
            return (worktree.path, notice)
        }
        // 前に片付けた作業を再開するときは、残しておいたブランチを使う。
        if git.ask("rev-parse", "--verify", "--quiet", "refs/heads/\(branch)") != nil {
            try git.run("worktree", "add", path, branch)
            return try added()
        }
        guard git.ask("remote", "get-url", "origin") != nil else {
            try git.run("worktree", "add", "-b", branch, path)
            return try added()
        }
        var notice: String?
        do {
            try git.run("fetch", "origin", timeout: 120)
        } catch {
            notice = "\(repository) の最新を取得できなかったため、手元にある内容から始めました。\n\((error as? ToddError)?.message ?? "\(error)")"
        }
        // 別のMacで始めた作業なら、その続きから始める。
        if git.ask("rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)") != nil {
            try git.run("worktree", "add", "--track", "-b", branch, path, "refs/remotes/origin/\(branch)")
        } else {
            try git.run("worktree", "add", "--no-track", "-b", branch, path, try defaultBranch(git))
        }
        return try added(notice)
    }

    /// originの既定ブランチ。cloneの方法によっては記録がないので、なければ問い合わせる。
    private func defaultBranch(_ git: Git) throws -> String {
        if let head = git.ask("symbolic-ref", "--quiet", "refs/remotes/origin/HEAD") { return head }
        _ = git.ask("remote", "set-head", "origin", "--auto")
        let candidates = [git.ask("symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"), "refs/remotes/origin/main", "refs/remotes/origin/master"]
        guard let found = candidates.compactMap({ $0 }).first(where: { git.ask("rev-parse", "--verify", "--quiet", $0) != nil }) else {
            throw ToddError(.failed, "originの既定ブランチが分かりません: \(git.folder)")
        }
        return found
    }

    private func prepareFolder(_ item: TaskItem, today: LocalDate) throws -> String {
        let manager = FileManager.default
        var path: String
        if let recorded = item.workspaces.lazy.compactMap(\.folder).first {
            path = LocalPath.expand(recorded)
            // 別のMacで作ったフォルダは、同じ名前で作り直す。
            if !manager.fileExists(atPath: path) {
                guard LocalPath.isPlain(path), URL(filePath: path).deletingLastPathComponent().path == paths.workspaces.standardizedFileURL.path else { throw outside(path) }
                try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
        } else if manager.fileExists(atPath: paths.legacyWorkFolder(item.id).path) {
            path = paths.legacyWorkFolder(item.id).path
        } else {
            try manager.createDirectory(at: paths.workspaces, withIntermediateDirectories: true)
            let name = Self.folderName(item.title, on: today)
            var number = 1
            repeat {
                path = paths.workspaces.appending(path: number == 1 ? name : "\(name)-\(number)").path
                number += 1
            } while manager.fileExists(atPath: path)
            try manager.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        guard isWorkFolder(path, of: item.id) else { throw outside(path) }
        try tasks.editWorkspaces(item.id) { workspaces in
            if !workspaces.contains(where: { $0.folder != nil }) { workspaces.append(TaskWorkspace(folder: LocalPath.abbreviate(path))) }
        }
        return path
    }

    private func outside(_ path: String) -> ToddError { ToddError(.failed, "作業フォルダが、決まった場所の外を指しています: \(path)") }

    /// 開発ツールが扱いやすいように、空白と、パスの区切りになる文字を置き換える。
    static func folderName(_ title: String, on date: LocalDate) -> String {
        var name = title.replacing(/[\s\/:\\\p{Cc}\p{Cf}]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        // ファイル名は255バイトまでである。
        while name.count > 60 || name.decomposedStringWithCanonicalMapping.utf8.count > 220 { name.removeLast() }
        return "\(date)_\(name.isEmpty ? "タスク" : name)"
    }

    /// リンクで別の場所を指していないか、たどった先で確かめる。
    private func isWorkFolder(_ path: String, of task: String) -> Bool {
        guard LocalPath.isPlain(path), let actual = LocalPath.canonical(path) else { return false }
        let name = URL(filePath: path).lastPathComponent
        let allowed = [
            LocalPath.canonical(paths.workspaces.path).map { "\($0)/\(name)" },
            LocalPath.canonical(paths.dataRoot.path).map { "\($0)/work/\(task)" },
        ]
        var isDirectory: ObjCBool = false
        return allowed.contains(actual) && !name.hasPrefix(".") && FileManager.default.fileExists(atPath: actual, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    // MARK: 片付け

    /// タスクの記録からリポジトリを外す。worktreeの場所が分からなくならないように、このMacに残っていれば断る。
    public func forget(_ task: String, repository: String) throws {
        guard try all()[task]?.contains(where: { $0.repository == repository }) != true else {
            throw ToddError(.failed, "このMacにworktreeが残っているため、外せません: \(repository)")
        }
        try tasks.editWorkspaces(task) { $0.removeAll { $0.repository == repository } }
    }

    private func worktrees(of task: String) throws -> [(path: String, main: String)] {
        // 完全に消すときは、ゴミ箱のタスクの作業場も片付ける。
        guard let item = try tasks.snapshot()[task] ?? tasks.deletedTasks().first(where: { $0.id == task })?.item else {
            throw ToddError(.notFound, "タスクが見つかりません")
        }
        let worktrees = local(item).filter { $0.repository != nil }
        guard !worktrees.isEmpty else { return [] }
        let known = try repositories.all()
        return try worktrees.map { workspace in
            guard let main = known[workspace.repository!], LinkedWorktree(workspace.path)?.repository == main else {
                throw ToddError(.failed, "ghqのリポジトリのworktreeではないため、片付けられません: \(workspace.path)")
            }
            // 記録は別の端末からも書き換えられる。オーナーが別の場所に作ったものを消さないようにする。
            guard LocalPath.isInside(workspace.path, paths.worktrees.path) else {
                throw ToddError(.failed, "\(LocalPath.abbreviate(paths.worktrees.path)) の外にあるworktreeは片付けません。不要なら `git worktree remove` で消してください: \(workspace.path)")
            }
            if let other = try owner(of: workspace.path, besides: task) {
                throw ToddError(.failed, "別のタスク「\(other)」も使っているため、片付けられません: \(workspace.path)")
            }
            return (workspace.path, main)
        }
    }

    /// 端末を止める前に、すべて片付けられるかを調べる。
    func requireClean(_ task: String) throws {
        let changed = try worktrees(of: task).filter { worktree in
            // `.todd` は、Gitの除外の設定がなければ、未追跡のファイルとして現れる。
            try Git(folder: worktree.path, environment: environment).run("status", "--porcelain").components(separatedBy: "\n")
                .contains { !$0.isEmpty && !($0 == "?? \(WorkMarker.name)" && WorkMarker.read(worktree.path) != nil) }
        }
        guard changed.isEmpty else {
            throw ToddError(.failed, "未コミットの変更があるため、片付けられません。先にコミットするか、変更を取り消してください\n"
                + changed.map { LocalPath.abbreviate($0.path) }.joined(separator: "\n"))
        }
    }

    /// worktreeを消す。同じ場所で再開できるように、ブランチとタスクの記録は残す。リポジトリを使わないフォルダも残す。
    func remove(_ task: String) throws {
        for (path, main) in try worktrees(of: task) {
            // `--force` を付けないので、未コミットの変更があればGitが断る。
            // 未追跡の `.todd` があっても断られるので先に消し、片付けられなければ戻す。
            // 除外の設定がないままコミットされていたら、消すと逆に変更とみなされる。
            let isTracked = Git(folder: path, environment: environment).ask("ls-files", "--", WorkMarker.name) != nil
            let marker = isTracked ? nil : WorkMarker.read(path)
            if marker != nil { WorkMarker.remove(from: path) }
            do {
                try Git(folder: main, environment: environment).run("worktree", "remove", path)
            } catch {
                _ = try? marker?.write(to: path)
                throw error
            }
        }
        ChangeNotification.post()
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }

/// `git worktree add` で作られ、もとのリポジトリにも登録されているフォルダ。
///
/// 片方だけなら誰でも書けるので、フォルダとリポジトリが互いを指していることを確かめる。
struct LinkedWorktree {
    let path: String
    /// もとのリポジトリの場所
    let repository: String

    init?(_ path: String) {
        guard let path = LocalPath.canonical(path),
              let pointer = Self.line(path + "/.git"), pointer.hasPrefix("gitdir: "),
              let entry = LocalPath.canonical(Self.absolute(String(pointer.dropFirst("gitdir: ".count)), from: path)),
              let back = Self.line(entry + "/gitdir"), LocalPath.canonical(Self.absolute(back, from: entry)) == path + "/.git" else { return nil }
        let folder = URL(filePath: entry).deletingLastPathComponent(), git = folder.deletingLastPathComponent()
        guard folder.lastPathComponent == "worktrees", git.lastPathComponent == ".git" else { return nil }
        self.path = path
        repository = git.deletingLastPathComponent().path
    }

    private static func absolute(_ path: String, from folder: String) -> String { path.hasPrefix("/") ? path : "\(folder)/\(path)" }

    private static func line(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 10_000 else { return nil }
        return (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .newlines)
    }
}
