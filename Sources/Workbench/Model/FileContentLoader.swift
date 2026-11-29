import Core
import DesignSystem
import Foundation

/// 把磁盘上的文件 / git 的 diff 变成 `TabContent`，再把 `TabContent` 变成渲染契约。
/// 纯函数，都是有分支的逻辑，配单测。
enum FileContentLoader {
    nonisolated static func load(_ url: URL, fileManager: FileManager) -> TabContent {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        let modified = attributes?[.modificationDate] as? Date
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard fileManager.fileExists(atPath: url.path) else {
            return .message(title: "文件不存在", detail: url.path)
        }
        switch FileCategory.forFile(named: url.lastPathComponent) {
        case .image:
            return .image(url: url, sizeBytes: size)
        case .pdf:
            return .message(title: "PDF 暂不支持预览", detail: "用系统预览打开：右键标签 → 用默认应用打开")
        case .markdown:
            return text(TextFileLoader.load(url, fileManager: fileManager), name: url.lastPathComponent) {
                .markdown(text: $0, encoding: $1, lineCount: $2, modified: modified)
            }
        case .code(let language):
            return text(TextFileLoader.load(url, fileManager: fileManager), name: url.lastPathComponent) {
                .code(text: $0, language: language, encoding: $1, lineCount: $2, modified: modified)
            }
        }
    }

    private static func text(_ loaded: LoadedContent, name: String, make: (String, String, Int) -> TabContent) -> TabContent {
        switch loaded {
        case .text(let text, let encoding, let lines): return make(text, encoding, lines)
        case .binary(let size): return .binary(sizeBytes: size)
        case .tooLarge(let size, let limit): return .tooLarge(sizeBytes: size, limit: limit)
        case .unreadable: return .message(title: "读不出文件", detail: name)
        }
    }

    /// 工作区变更的 diff；`commit` 给了就是那次提交里这个文件的 diff。
    nonisolated static func loadDiff(_ change: GitChange, in commit: GitCommit? = nil, git: GitClient, repositoryRoot: URL) async -> TabContent {
        await loadDiff(change, revisions: commit.map { ($0.diffBase, $0.hash) }, git: git, repositoryRoot: repositoryRoot)
    }

    /// `revisions` 给了就是这两版之间（一次提交、一段区间）这个文件的 diff；nil 是工作区对比 HEAD。
    nonisolated static func loadDiff(_ change: GitChange, revisions: (base: String, target: String)?, git: GitClient, repositoryRoot: URL) async -> TabContent {
        do {
            let raw: String
            if let revisions {
                raw = try await git.diff(change: change, base: revisions.base, target: revisions.target, repositoryRoot: repositoryRoot)
            } else {
                raw = try await git.diff(change: change, repositoryRoot: repositoryRoot)
            }
            let diff = UnifiedDiffParser.parse(raw)
            let language = Language.forFile(named: change.fileName)
            guard !diff.isBinary else { return .diff(diff, language: language) }
            // 大文件仍可阅读 git 补丁；全文读取失败时不把缺失的一侧冒充为空文件。
            do {
                let old: String?
                if change.kind == .added || change.kind == .untracked { old = "" }
                else { old = try await git.textContent(path: change.originalPath ?? change.path, revision: revisions?.base ?? "HEAD", repositoryRoot: repositoryRoot) }
                let new: String?
                if change.kind == .deleted { new = "" }
                else if let revisions { new = try await git.textContent(path: change.path, revision: revisions.target, repositoryRoot: repositoryRoot) }
                else if case .text(let text, _, _) = TextFileLoader.load(repositoryRoot.appendingPathComponent(change.path), limit: 2 * 1024 * 1024) { new = text }
                else { new = nil }
                if let old, let new { return .textDiff(oldText: old, newText: new, language: language) }
            } catch { /* 保留可读的补丁，不隐藏已有差异。 */ }
            return .diff(diff, language: language)
        } catch {
            return .message(title: "取不到 diff", detail: error.userFacingDescription)
        }
    }

    /// 可编辑的工作区 diff：左边基线（HEAD），右边文档（含草稿）。
    static func editableDiff(change: GitChange, document: TabContent, draft: String?, base: String?, filePath: String, cursor: EditorCursor?, history: EditorHistory? = nil, mode: DiffViewMode) -> RenderPayload.Content {
        let language = Language.forFile(named: change.fileName)
        let newText = draft ?? document.text ?? ""
        let matching = history.flatMap { $0.textHash == EditorHistory.hash(newText) ? $0.json : nil }
        return .diff(
            path: change.path, language: language.highlightID,
            diff: FileDiff(oldPath: nil, newPath: change.path, isBinary: false, hunks: []), mode: mode, emptyReason: nil,
            edit: DiffEdit(oldText: base ?? "", newText: newText, filePath: filePath, cursor: cursor, history: matching)
        )
    }

    /// 开着的内容与磁盘上的是否已经对不上。
    static func isStale(_ content: TabContent, modifiedOnDisk: Date?, exists: Bool) -> Bool {
        switch content {
        case .loading: return false
        // 之前显示「文件不存在」之类的提示，文件回来了就该重读
        case .message: return exists
        case .code, .markdown: return !exists || modifiedOnDisk != content.modificationDate
        default: return !exists || modifiedOnDisk != nil
        }
    }
}

extension TabContent {
    /// 这份内容在 WebView 里怎么画。`draft` 是还没保存的文本（有就画它）；`editable` 决定用编辑器还是只读视图。
    func renderContent(for tab: EditorTab, diffMode: DiffViewMode, draft: String? = nil, editable: Bool = false, base: String? = nil) -> RenderPayload.Content {
        let path = tab.fileURL?.path ?? tab.diffChange?.path ?? tab.comparison?.renderPath ?? ""
        switch self {
        case .loading:
            return .message(title: "", detail: "")
        case .code(let text, let language, _, _, _):
            if language == .drawio {
                if tab.drawioView == .preview { return .drawio(path: path, text: text) }
                return .code(path: path, text: text, language: language.highlightID, editable: false)
            }
            if let url = tab.fileURL, FileCategory.isHTML(named: url.lastPathComponent), tab.htmlView == .preview {
                return .html(path: path, text: draft ?? text, documentDirectory: url.deletingLastPathComponent())
            }
            return .code(path: path, text: draft ?? text, language: language.highlightID, editable: editable, cursor: tab.cursor, base: base, history: tab.history(matching: draft ?? text))
        case .markdown(let text, _, _, _):
            return .markdown(
                path: path, markdown: draft ?? text,
                documentDirectory: tab.fileURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/"),
                view: tab.markdownView, editable: editable, cursor: tab.cursor, base: base, history: tab.history(matching: draft ?? text)
            )
        case .image(let url, let size):
            return .image(path: url.path, url: url, sizeText: Self.byteCount(size))
        case .binary(let size):
            return .message(title: "二进制文件", detail: "\(tab.title) · \(Self.byteCount(size))\n这个阅读器只显示文本。")
        case .tooLarge(let size, let limit):
            return .message(title: "文件太大", detail: "\(Self.byteCount(size))，超过 \(Self.byteCount(limit)) 的阅读上限。")
        case .diff(let diff, let language):
            let emptyReason = diff.isEmpty && tab.diffChange?.kind == .untracked ? "这是一个空文件。" : nil
            return .diff(path: path, language: language.highlightID, diff: diff, mode: diffMode, emptyReason: emptyReason)
        case .textDiff(let old, let new, let language):
            return .diff(path: path, language: language.highlightID,
                         diff: FileDiff(oldPath: nil, newPath: path, isBinary: false, hunks: []), mode: diffMode, emptyReason: nil,
                         edit: DiffEdit(oldText: old, newText: new, filePath: path, cursor: tab.cursor, readOnly: true,
                                        displayPath: tab.comparison?.right))
        case .editableDiff:
            // 要文档内容才画得出来，由 ProjectSession.renderActiveTab 走 editableDiff(change:document:…)
            return .message(title: "", detail: "")
        case .message(let title, let detail):
            return .message(title: title, detail: detail)
        }
    }
}
