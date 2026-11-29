import Core
import DesignSystem
import Foundation

struct ComparisonTab: Equatable {
    let id = UUID()
    let left: String
    let right: String
    let title: String
    /// 用文件扩展名选择着色模式，并为渲染器提供不与文件或 Git diff 冲突的路径标识。
    let languageFilename: String

    var renderPath: String { "comparison/\(id.uuidString)/\(languageFilename)" }
}

/// 编辑区的一个标签。文件标签可以编辑（未保存的文本放在 `ProjectSession.drafts`，不在这里）；diff 标签只读。
struct EditorTab: Identifiable, Equatable {
    enum Kind: Equatable {
        case file(URL)
        /// 工作区相对 HEAD 的变更。
        case diff(GitChange)
        /// 某次历史提交里一个文件的变更。
        case commitDiff(GitCommit, GitChange)
        /// 一段提交合起来（历史多选、与分支比较）里一个文件的变更。
        case rangeDiff(GitCommitRange, GitChange)
        case comparison(ComparisonTab)
    }

    let id: String
    let kind: Kind
    /// IDEA 的「预览标签」：变更列表单击、Markdown 链接打开的内容占用同一个标签，双击才固定下来。
    var isPreview: Bool
    /// 切走时记下的滚动位置，切回来恢复。
    var scrollTop: Double = 0
    /// 真正看过 diff 后才置为 true，切回来优先恢复位置。
    var hasDiffPosition = false
    /// 布局无关的 diff 阅读现场，切模式 / 切标签时一起恢复。
    var diffViewState: String?
    /// 普通编辑器的折叠现场（页面产生的不透明 JSON，带全文哈希，文本变了页面自己丢弃），切主题 / 切标签重建编辑器后恢复。
    var foldState: String?
    /// 切走时记下的光标位置（只有编辑器才有）。
    var cursor: EditorCursor?
    /// 切走时记下的编辑器撤销历史（CodeMirror `getHistory()` 的 JSON 文本）连同它对应的那份文本的哈希：
    /// 只有重画时的文本与记历史时的一模一样才装回去（`history(matching:)`）——同一文档的另一个标签改过、重命名重读、
    /// 磁盘上被别人改过之后，历史里的位置都对不上新内容，CodeMirror 的 `setHistory` 不校验，装回去 ⌘Z 会撕坏正文。
    var history: EditorHistory?
    /// 已经去 `EditorHistoryStore` 里找过这个标签的历史了（打开后第一次画的时候找一次；磁盘内容重读后再找一次）。
    var lookedUpStoredHistory = false

    /// 要画的文本就是记历史时的那份才给历史，否则从头记。
    func history(matching text: String) -> String? {
        guard let history, history.textHash == EditorHistory.hash(text) else { return nil }
        return history.json
    }
    /// Markdown 标签：看渲染结果、看源码，还是分栏。
    var markdownView: MarkdownView = .preview
    var htmlView: HTMLView = .preview
    var drawioView: DrawioView = .preview

    init(kind: Kind, isPreview: Bool) {
        self.kind = kind
        self.isPreview = isPreview
        switch kind {
        case .file(let url): id = Self.id(forFile: url)
        case .diff(let change): id = Self.id(forDiff: change)
        case .commitDiff(let commit, let change): id = Self.id(forCommit: commit, change: change)
        case .rangeDiff(let range, let change): id = Self.id(forRange: range, change: change)
        case .comparison(let comparison): id = "comparison:" + comparison.id.uuidString
        }
    }

    /// 标签 id 的拼法只在这几处：别处要按内容找标签时用它们，不要临时构造一个 EditorTab。
    /// 文件标签的 id 同时也是「文档 id」：diff 标签编辑的文件与文件标签共用同一份内容、基线、草稿。
    static func id(forFile url: URL) -> String { "file:" + url.path }
    /// 从文档 id 反推文件 URL。
    static func fileURL(fromID id: String) -> URL? {
        guard id.hasPrefix("file:") else { return nil }
        return URL(fileURLWithPath: String(id.dropFirst(5)))
    }
    static func id(forDiff change: GitChange) -> String { "diff:" + change.path }
    static func id(forCommit commit: GitCommit, change: GitChange) -> String { "commit:" + commit.hash + ":" + change.path }
    static func id(forRange range: GitCommitRange, change: GitChange) -> String { "range:" + range.id + ":" + change.path }

    var title: String {
        switch kind {
        case .file(let url): return url.lastPathComponent
        case .diff(let change), .commitDiff(_, let change), .rangeDiff(_, let change): return change.fileName
        case .comparison(let comparison): return comparison.title
        }
    }

    var fileURL: URL? {
        if case .file(let url) = kind { return url }
        return nil
    }

    /// **工作区**的变更。git 状态刷新后要据此关掉已消失的 diff 标签，历史提交的 diff 不在其列。
    var change: GitChange? {
        if case .diff(let change) = kind { return change }
        return nil
    }

    /// 历史提交的 diff：哪次提交、哪个文件。
    var commitDiff: (commit: GitCommit, change: GitChange)? {
        if case .commitDiff(let commit, let change) = kind { return (commit, change) }
        return nil
    }

    /// 一段提交合起来的 diff：哪段区间、哪个文件。
    var rangeDiff: (range: GitCommitRange, change: GitChange)? {
        if case .rangeDiff(let range, let change) = kind { return (range, change) }
        return nil
    }

    /// 历史里的 diff（单个提交或一段区间）比的是哪两版：加载内容、跨文件导航都只看这两个值。工作区 diff 与文件是 nil。
    var historyRevisions: (base: String, target: String)? {
        switch kind {
        case .commitDiff(let commit, _): return (commit.diffBase, commit.hash)
        case .rangeDiff(let range, _): return (range.base, range.target)
        case .file, .diff, .comparison: return nil
        }
    }

    /// 历史 diff 的文件列表在 `HistoryController.files` 里的键：单个提交是 hash，区间是 `range.id`。
    var historyFilesKey: String? {
        switch kind {
        case .commitDiff(let commit, _): return commit.id
        case .rangeDiff(let range, _): return range.id
        case .file, .diff, .comparison: return nil
        }
    }

    /// 任一种 diff 标签对应的变更（面包屑、定位文件、渲染路径用）。
    var diffChange: GitChange? {
        switch kind {
        case .file, .comparison: return nil
        case .diff(let change), .commitDiff(_, let change), .rangeDiff(_, let change): return change
        }
    }

    var comparison: ComparisonTab? {
        if case .comparison(let comparison) = kind { return comparison }
        return nil
    }

    var isDiff: Bool { diffChange != nil || comparison != nil }
}

/// 一个标签里装的内容，加载完成后放进 `ProjectSession.contents`。
enum TabContent: Equatable {
    case loading
    case code(text: String, language: Language, encoding: String, lineCount: Int, modified: Date?)
    case markdown(text: String, encoding: String, lineCount: Int, modified: Date?)
    case image(url: URL, sizeBytes: Int)
    case binary(sizeBytes: Int)
    case tooLarge(sizeBytes: Int, limit: Int)
    case diff(FileDiff, language: Language)
    case textDiff(oldText: String, newText: String, language: Language)
    /// 可编辑的工作区 diff：两份全文由编辑器自己比。文件本身的内容在 `contents[documentID]`（与文件标签共用）。
    case editableDiff(documentID: String)
    case message(title: String, detail: String)

    /// 状态栏右侧那几格。
    var statusSummary: [String] {
        switch self {
        case .code(_, let language, let encoding, let lineCount, _):
            return ["\(lineCount) 行", encoding, language.name]
        case .markdown(_, let encoding, let lineCount, _):
            return ["\(lineCount) 行", encoding, "Markdown"]
        case .image(_, let size):
            return [Self.byteCount(size), "图片"]
        case .binary(let size):
            return [Self.byteCount(size), "二进制"]
        case .diff(let diff, let language):
            return diff.isBinary ? ["二进制"] : ["+\(diff.addedCount) −\(diff.removedCount)", language.name]
        default:
            return []
        }
    }

    var modificationDate: Date? {
        switch self {
        case .code(_, _, _, _, let modified), .markdown(_, _, _, let modified): return modified
        default: return nil
        }
    }

    /// 文本内容（代码 / Markdown）；其它种类为 nil。
    var text: String? {
        switch self {
        case .code(let text, _, _, _, _), .markdown(let text, _, _, _): return text
        default: return nil
        }
    }

    /// 读进来时用的编码名，保存时按它编回去。
    var encodingName: String? {
        switch self {
        case .code(_, _, let encoding, _, _), .markdown(_, let encoding, _, _): return encoding
        default: return nil
        }
    }

    /// 保存之后：同一份内容换上新文本与磁盘上的修改时间。
    func replacingText(_ text: String, modified: Date?) -> TabContent {
        let lines = TextFileLoader.lineCount(of: text)
        switch self {
        case .code(_, let language, let encoding, _, _): return .code(text: text, language: language, encoding: encoding, lineCount: lines, modified: modified)
        case .markdown(_, let encoding, _, _): return .markdown(text: text, encoding: encoding, lineCount: lines, modified: modified)
        default: return self
        }
    }

    static func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// 左侧工具窗口。
enum ToolWindow: String {
    case project
    case commit
    case history
    /// 在项目中查找（全项目文本搜索）。
    case find
}

extension ChangeKind {
    /// 变更列表右侧的状态字。
    var label: String {
        switch self {
        case .added: return "新增"
        case .modified: return "修改"
        case .deleted: return "删除"
        case .renamed: return "重命名"
        case .conflicted: return "冲突"
        case .untracked: return "未跟踪"
        }
    }
}

/// 编辑器的撤销历史与它对应的文本（指纹）。
/// 指纹的口径在 `TextFingerprint`（行尾归一后的 SHA-256）：要落盘、重启后再比（`EditorHistoryStore`），
/// 而且记历史时拿的是编辑器里的 LF 文本、重开时手里的是磁盘上的样子（可能是 CRLF）。
struct EditorHistory: Equatable {
    let json: String
    let textHash: String

    init(json: String, text: String) {
        self.json = json
        textHash = Self.hash(text)
    }

    init(json: String, textHash: String) {
        self.json = json
        self.textHash = textHash
    }

    static func hash(_ text: String) -> String { TextFingerprint.of(text) }
}
