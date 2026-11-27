import SwiftUI
import AppKit
import ApplicationServices

// MARK: - Models

enum EditOp: Sendable {
    case partial(fileQuery: String, oldCode: String, newCode: String)
    case replace(fileQuery: String, content: String)
    case create(relativePath: String, content: String)

    var summary: String {
        switch self {
        case .partial(let file, _, _):
            return "partial edit -> \(file)"
        case .replace(let file, _):
            return "replace file -> \(file)"
        case .create(let path, _):
            return "create file -> \(path)"
        }
    }
}

struct FileBackup: Sendable {
    let url: URL
    let previousContent: String? // nil means file did not exist before
}

struct ApplyReport: Sendable {
    let logs: [String]
    let backups: [FileBackup]
}

struct ContextGatherReport: Sendable {
    let clipboardText: String
    let includedPaths: [String]
    let missingQueries: [String]
}

enum PatchError: LocalizedError {
    case parseFailed(String)
    case fileNotFound(String)
    case ambiguousFile(String, [String])
    case oldBlockNotFound(String, String)
    case oldBlockMultipleMatches(String, Int)
    case invalidPath(String)

    var errorDescription: String? {
        switch self {
        case .parseFailed(let msg):
            return "parse error: \(msg)"
        case .fileNotFound(let file):
            return "file not found in project: \(file)"
        case .ambiguousFile(let file, let matches):
            return "multiple files match '\(file)': \(matches.joined(separator: ", ")). specify path from repo root."
        case .oldBlockNotFound(let file, let preview):
            return "old code block not found in \(file):\n\(preview)"
        case .oldBlockMultipleMatches(let file, let count):
            return "old code block matched \(count) times in \(file) (must match exactly once)."
        case .invalidPath(let path):
            return "invalid path: \(path)"
        }
    }
}

// MARK: - Parser & Patch Engine

enum PatchEngine {
    private enum SectionState {
        case idle
        case partialOld(fileQuery: String, lines: [String])
        case partialNew(fileQuery: String, oldLines: [String], lines: [String])
        case replaceFile(fileQuery: String, lines: [String])
        case createFile(relativePath: String, lines: [String])
    }

    private enum Directive {
        case partialStart(String)
        case partialToThis
        case replace(String)
        case create(String)
    }

    static func hasEditDirectives(_ rawInput: String) -> Bool {
        let normalized = normalizeText(rawInput)
        var inFence = false
        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence, matchDirective(line) != nil {
                return true
            }
        }
        return false
    }

    static func parseFileRequest(_ rawInput: String) -> [String] {
        let normalized = normalizeText(rawInput)
        guard !hasEditDirectives(normalized) else { return [] }

        let lines = normalized.components(separatedBy: "\n")
        var collected: [String] = []
        var collectingNeedFiles = false

        for line in lines {
            var candidate = line.trimmingCharacters(in: .whitespaces)
            if candidate.hasPrefix("```") { continue }

            let cleanedHeader = stripMarkdownWrappers(candidate)
            if let inlineTail = firstCapture(
                pattern: #"^need\s+files?\s*:(.*)$"#,
                in: cleanedHeader
            ) {
                collectingNeedFiles = true
                let tailParts = inlineTail
                    .components(separatedBy: ",")
                    .map { extractFileToken(from: $0) }
                    .compactMap { $0 }
                collected.append(contentsOf: tailParts)
                continue
            }

            if collectingNeedFiles {
                if candidate.isEmpty {
                    if !collected.isEmpty {
                        continue
                    }
                    continue
                }

                // stop if the AI appended trailing conversational prose after the list
                if let token = extractFileToken(from: candidate) {
                    collected.append(token)
                } else if !collected.isEmpty {
                    break
                }
            }
        }

        if !collected.isEmpty {
            return deduplicatePreservingOrder(collected)
        }

        // fallback for prose like "please share SiteSettings.kt, ..., and res/values/strings.xml for context."
        let lower = normalized.lowercased()
        let contextHints = ["share", "need", "send", "provide", "context", "show", "see", "paste"]
        if contextHints.contains(where: { lower.contains($0) }) {
            let pattern = #"(?:[A-Za-z0-9_.\-]+/)*[A-Za-z0-9_.\-]+\.(?:kt|kts|java|xml|json|js|mjs|ts|tsx|jsx|html|css|gradle|toml|pro|properties|txt|md|yaml|yml|aidl|cpp|cc|h|c|sh)\b"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
                let matches = regex.matches(in: normalized, options: [], range: nsRange)
                let tokens = matches.compactMap { match -> String? in
                    guard let range = Range(match.range, in: normalized) else { return nil }
                    return cleanPath(String(normalized[range]))
                }
                return deduplicatePreservingOrder(tokens)
            }
        }

        return []
    }

    static func gatherContextFiles(queries: [String], projectRoot: URL) throws -> ContextGatherReport {
        var seenURLs = Set<URL>()
        var includedPaths: [String] = []
        var missingQueries: [String] = []
        var sections: [String] = []

        for query in queries {
            do {
                let candidates = try resolveCandidates(for: query, in: projectRoot)
                for url in candidates.sorted(by: { $0.path < $1.path }) {
                    let standardized = url.standardizedFileURL
                    guard !seenURLs.contains(standardized) else { continue }
                    seenURLs.insert(standardized)

                    let rel = relativePath(of: standardized, from: projectRoot)
                    let content = try String(contentsOf: standardized, encoding: .utf8)
                        .replacingOccurrences(of: "\r\n", with: "\n")
                    let lang = markdownLanguage(for: standardized)
                    let trimmedContent = content.hasSuffix("\n") ? String(content.dropLast()) : content

                    let block = """
                    \(rel):
                    ```\(lang)
                    \(trimmedContent)
                    ```
                    """
                    sections.append(block)
                    includedPaths.append(rel)
                }
            } catch PatchError.fileNotFound {
                missingQueries.append(query)
            }
        }

        let clipboardText: String
        if sections.isEmpty {
            clipboardText = ""
        } else {
            clipboardText = "here are the requested files:\n\n" + sections.joined(separator: "\n\n")
        }

        return ContextGatherReport(
            clipboardText: clipboardText,
            includedPaths: includedPaths,
            missingQueries: missingQueries
        )
    }

    static func parse(_ rawInput: String) throws -> [EditOp] {
        let normalized = normalizeText(rawInput)
        let lines = normalized.components(separatedBy: "\n")
        var ops: [EditOp] = []
        var state: SectionState = .idle
        var inFence = false

        func flushCurrentState() throws {
            switch state {
            case .idle:
                break
            case .partialOld(let file, _):
                throw PatchError.parseFailed("missing 'to this:' for partial edit in \(file)")
            case .partialNew(let file, let oldLines, let newLines):
                let oldCode = extractCodeBlock(from: oldLines)
                let newCode = extractCodeBlock(from: newLines)
                guard !oldCode.isEmpty else {
                    throw PatchError.parseFailed("empty old code block for \(file)")
                }
                ops.append(.partial(fileQuery: file, oldCode: oldCode, newCode: newCode))
            case .replaceFile(let file, let bodyLines):
                let content = extractCodeBlock(from: bodyLines)
                ops.append(.replace(fileQuery: file, content: content))
            case .createFile(let path, let bodyLines):
                let content = extractCodeBlock(from: bodyLines)
                ops.append(.create(relativePath: path, content: content))
            }
            state = .idle
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                appendLine(line, to: &state)
                continue
            }

            if !inFence, let directive = matchDirective(line) {
                switch directive {
                case .partialStart(let file):
                    try flushCurrentState()
                    state = .partialOld(fileQuery: file, lines: [])
                case .partialToThis:
                    guard case .partialOld(let file, let oldLines) = state else {
                        throw PatchError.parseFailed("found 'to this:' without a preceding 'in <file>, change this:'")
                    }
                    state = .partialNew(fileQuery: file, oldLines: oldLines, lines: [])
                case .replace(let file):
                    try flushCurrentState()
                    state = .replaceFile(fileQuery: file, lines: [])
                case .create(let path):
                    try flushCurrentState()
                    state = .createFile(relativePath: path, lines: [])
                }
                continue
            }

            appendLine(line, to: &state)
        }

        try flushCurrentState()

        if ops.isEmpty {
            throw PatchError.parseFailed("no valid edit instructions found. check that your pasted text uses your template headers.")
        }
        return ops
    }

    private static func normalizeText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func stripMarkdownWrappers(_ line: String) -> String {
        var candidate = line.trimmingCharacters(in: .whitespaces)
        if candidate.hasPrefix("- ") || candidate.hasPrefix("* ") || candidate.hasPrefix("• ") {
            candidate = String(candidate.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        while candidate.hasPrefix("#") {
            candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return candidate.replacingOccurrences(of: "**", with: "")
    }

    private static func extractFileToken(from rawLine: String) -> String? {
        var candidate = stripMarkdownWrappers(rawLine)
        // strip optional numbered list prefix like "1. "
        if let stripped = firstCapture(pattern: #"^\d+\.\s+(.+)$"#, in: candidate) {
            candidate = stripped
        }
        candidate = candidate.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;`\"'")))
        guard !candidate.isEmpty else { return nil }

        // take leading path token if there is a trailing parenthetical comment
        let firstToken = candidate.components(separatedBy: .whitespaces).first ?? ""
        let cleaned = cleanPath(firstToken.trimmingCharacters(in: CharacterSet(charactersIn: ",;:")))
        guard !cleaned.isEmpty else { return nil }

        // must look like a file name or relative path (has '.' or '/') and no spaces
        if cleaned.contains(".") || cleaned.contains("/") {
            return cleaned
        }
        return nil
    }

    private static func deduplicatePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items where !seen.contains(item) {
            seen.insert(item)
            result.append(item)
        }
        return result
    }

    private static func markdownLanguage(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "kt", "kts": return "kotlin"
        case "java": return "java"
        case "xml": return "xml"
        case "json": return "json"
        case "js", "mjs": return "javascript"
        case "ts", "tsx": return "typescript"
        case "html", "htm": return "html"
        case "css": return "css"
        case "gradle": return "groovy"
        case "toml": return "toml"
        case "pro", "properties": return "properties"
        case "md": return "markdown"
        case "yaml", "yml": return "yaml"
        case "sh": return "bash"
        default: return ""
        }
    }

    private static func appendLine(_ line: String, to state: inout SectionState) {
        switch state {
        case .idle:
            break
        case .partialOld(let file, var lines):
            lines.append(line)
            state = .partialOld(fileQuery: file, lines: lines)
        case .partialNew(let file, let oldLines, var lines):
            lines.append(line)
            state = .partialNew(fileQuery: file, oldLines: oldLines, lines: lines)
        case .replaceFile(let file, var lines):
            lines.append(line)
            state = .replaceFile(fileQuery: file, lines: lines)
        case .createFile(let path, var lines):
            lines.append(line)
            state = .createFile(relativePath: path, lines: lines)
        }
    }

    private static func matchDirective(_ rawLine: String) -> Directive? {
        let candidate = stripMarkdownWrappers(rawLine)
        guard !candidate.isEmpty else { return nil }

        if let file = firstCapture(
            pattern: #"^in\s+`?([^,\n]+?)`?\s*,\s*change\s+this\s*:\s*$"#,
            in: candidate
        ) {
            return .partialStart(cleanPath(file))
        }

        if firstCapture(pattern: #"^(to\s+this)\s*:\s*$"#, in: candidate) != nil {
            return .partialToThis
        }

        if let file = firstCapture(
            pattern: #"^in\s+`?([^,\n]+?)`?\s*,\s*replace\s+the\s+file\s+contents\s+with\s*:\s*$"#,
            in: candidate
        ) {
            return .replace(cleanPath(file))
        }

        if let path = firstCapture(
            pattern: #"^add\s+new\s+file\s+`?([^\n:]+?)`?\s*:\s*$"#,
            in: candidate
        ) {
            return .create(cleanPath(path))
        }

        return nil
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    private static func cleanPath(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'"))
        var result = raw.trimmingCharacters(in: trimSet)
        if result.hasPrefix("./") {
            result = String(result.dropFirst(2))
        }
        while result.hasPrefix("/") {
            result = String(result.dropFirst())
        }
        return result
    }

    private static func extractCodeBlock(from lines: [String]) -> String {
        var fencedBlocks: [[String]] = []
        var currentBlock: [String]? = nil

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let active = currentBlock {
                    fencedBlocks.append(active)
                    currentBlock = nil
                } else {
                    currentBlock = []
                }
            } else if currentBlock != nil {
                currentBlock?.append(line)
            }
        }

        if let firstFenced = fencedBlocks.first {
            return firstFenced.joined(separator: "\n")
        }

        var start = 0
        var end = lines.count
        while start < end && lines[start].trimmingCharacters(in: .whitespaces).isEmpty {
            start += 1
        }
        while end > start && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        guard start < end else { return "" }
        return lines[start..<end].joined(separator: "\n")
    }

    // MARK: - Apply & Backup

    static func apply(ops: [EditOp], projectRoot: URL, dryRun: Bool = false) throws -> ApplyReport {
        var workingFiles: [URL: String] = [:]
        var originalSnapshots: [URL: String?] = [:]
        var logs: [String] = []

        func readFile(_ url: URL) throws -> String {
            if let cached = workingFiles[url] {
                return cached
            }
            let content = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\r\n", with: "\n")
            workingFiles[url] = content
            if originalSnapshots[url] == nil {
                originalSnapshots[url] = content
            }
            return content
        }

        for op in ops {
            switch op {
            case .partial(let fileQuery, let oldCode, let newCode):
                let candidates = try resolveCandidates(for: fileQuery, in: projectRoot)
                let targetURL = try pickUniqueCandidateForPartialEdit(
                    candidates: candidates,
                    fileQuery: fileQuery,
                    oldCode: oldCode,
                    projectRoot: projectRoot,
                    readFile: readFile
                )
                let content = try readFile(targetURL)
                let updated = try applyPartialReplacement(
                    in: content,
                    oldCode: oldCode,
                    newCode: newCode,
                    fileLabel: relativePath(of: targetURL, from: projectRoot)
                )
                workingFiles[targetURL] = updated
                logs.append("patched \(relativePath(of: targetURL, from: projectRoot))")

            case .replace(let fileQuery, let newContent):
                let candidates = try resolveCandidates(for: fileQuery, in: projectRoot)
                guard candidates.count == 1, let targetURL = candidates.first else {
                    let rels = candidates.map { relativePath(of: $0, from: projectRoot) }
                    throw PatchError.ambiguousFile(fileQuery, rels)
                }
                _ = try readFile(targetURL)
                workingFiles[targetURL] = ensureTrailingNewline(newContent)
                logs.append("replaced \(relativePath(of: targetURL, from: projectRoot))")

            case .create(let relPath, let newContent):
                guard !relPath.isEmpty, !relPath.contains("..") else {
                    throw PatchError.invalidPath(relPath)
                }
                let targetURL = projectRoot.appendingPathComponent(relPath)
                if originalSnapshots[targetURL] == nil {
                    if FileManager.default.fileExists(atPath: targetURL.path) {
                        originalSnapshots[targetURL] = try String(contentsOf: targetURL, encoding: .utf8)
                    } else {
                        originalSnapshots[targetURL] = .some(nil)
                    }
                }
                workingFiles[targetURL] = ensureTrailingNewline(newContent)
                logs.append("created \(relPath)")
            }
        }

        if dryRun {
            return ApplyReport(logs: logs.map { "[dry run] \($0)" }, backups: [])
        }

        var backups: [FileBackup] = []
        for (url, newText) in workingFiles {
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let prev = originalSnapshots[url] ?? nil
            backups.append(FileBackup(url: url, previousContent: prev))
            try newText.write(to: url, atomically: true, encoding: .utf8)
        }

        return ApplyReport(logs: logs, backups: backups)
    }

    static func undo(_ backups: [FileBackup], projectRoot: URL) throws -> [String] {
        var logs: [String] = []
        for backup in backups {
            let rel = relativePath(of: backup.url, from: projectRoot)
            if let oldText = backup.previousContent {
                try oldText.write(to: backup.url, atomically: true, encoding: .utf8)
                logs.append("restored \(rel)")
            } else if FileManager.default.fileExists(atPath: backup.url.path) {
                try FileManager.default.removeItem(at: backup.url)
                logs.append("removed \(rel)")
            }
        }
        return logs
    }

    private static func resolveCandidates(for fileQuery: String, in root: URL) throws -> [URL] {
        let direct = root.appendingPathComponent(fileQuery)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), !isDir.boolValue {
            return [direct]
        }

        let targetName = (fileQuery as NSString).lastPathComponent
        let ignoredDirs: Set<String> = [".git", ".gradle", ".idea", "build", ".kotlin", "captures"]
        var matches: [URL] = []

        if let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                let resource = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
                if resource?.isDirectory == true {
                    if ignoredDirs.contains(name) {
                        enumerator.skipDescendants()
                    }
                    continue
                }

                if fileQuery.contains("/") {
                    let rel = relativePath(of: fileURL, from: root)
                    if rel == fileQuery || rel.hasSuffix("/" + fileQuery) {
                        matches.append(fileURL)
                    }
                } else if name == targetName {
                    matches.append(fileURL)
                }
            }
        }

        if matches.isEmpty {
            throw PatchError.fileNotFound(fileQuery)
        }
        return matches
    }

    private static func pickUniqueCandidateForPartialEdit(
        candidates: [URL],
        fileQuery: String,
        oldCode: String,
        projectRoot: URL,
        readFile: (URL) throws -> String
    ) throws -> URL {
        if candidates.count == 1 {
            return candidates[0]
        }

        var matchingFiles: [URL] = []
        for url in candidates {
            let content = try readFile(url)
            if exactRanges(of: oldCode, in: content).count == 1 ||
                trailingTrimmedLineMatchIndices(needle: oldCode, haystack: content).count == 1 {
                matchingFiles.append(url)
            }
        }

        if matchingFiles.count == 1 {
            return matchingFiles[0]
        }
        let rels = candidates.map { relativePath(of: $0, from: projectRoot) }
        throw PatchError.ambiguousFile(fileQuery, rels)
    }

    private static func applyPartialReplacement(
        in content: String,
        oldCode: String,
        newCode: String,
        fileLabel: String
    ) throws -> String {
        let exact = exactRanges(of: oldCode, in: content)
        if exact.count == 1 {
            return content.replacingCharacters(in: exact[0], with: newCode)
        }
        if exact.count > 1 {
            throw PatchError.oldBlockMultipleMatches(fileLabel, exact.count)
        }

        let lineMatches = trailingTrimmedLineMatchIndices(needle: oldCode, haystack: content)
        if lineMatches.count == 1 {
            var hayLines = content.components(separatedBy: "\n")
            let needleCount = oldCode.components(separatedBy: "\n").count
            let newLines = newCode.components(separatedBy: "\n")
            let start = lineMatches[0]
            hayLines.replaceSubrange(start..<(start + needleCount), with: newLines)
            return hayLines.joined(separator: "\n")
        }
        if lineMatches.count > 1 {
            throw PatchError.oldBlockMultipleMatches(fileLabel, lineMatches.count)
        }

        let preview = oldCode.components(separatedBy: "\n").prefix(5).joined(separator: "\n")
        throw PatchError.oldBlockNotFound(fileLabel, preview)
    }

    private static func exactRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var cursor = haystack.startIndex
        while cursor < haystack.endIndex,
              let found = haystack.range(of: needle, range: cursor..<haystack.endIndex) {
            ranges.append(found)
            cursor = found.upperBound
        }
        return ranges
    }

    private static func trailingTrimmedLineMatchIndices(needle: String, haystack: String) -> [Int] {
        let hayLines = haystack.components(separatedBy: "\n").map(trimTrailingHorizontalWhitespace)
        let needleLines = needle.components(separatedBy: "\n").map(trimTrailingHorizontalWhitespace)
        guard !needleLines.isEmpty, hayLines.count >= needleLines.count else { return [] }

        var indices: [Int] = []
        for i in 0...(hayLines.count - needleLines.count) {
            if Array(hayLines[i..<(i + needleLines.count)]) == needleLines {
                indices.append(i)
            }
        }
        return indices
    }

    private static func trimTrailingHorizontalWhitespace(_ s: String) -> String {
        var result = s
        while let last = result.last, last == " " || last == "\t" {
            result.removeLast()
        }
        return result
    }

    private static func ensureTrailingNewline(_ text: String) -> String {
        text.hasSuffix("\n") ? text : text + "\n"
    }

    private static func relativePath(of url: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        if filePath.hasPrefix(rootPath + "/") {
            return String(filePath.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }
}

// MARK: - Android Studio Automation

enum AndroidStudioRunner {
    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func activateAndRun() -> String {
        guard let studio = findAndroidStudioApp() else {
            return "applied edits, but Android Studio is not currently running."
        }

        guard isAccessibilityTrusted(prompt: true) else {
            return "applied edits. grant Accessibility access in System Settings -> Privacy & Security -> Accessibility, then retry Run."
        }

        studio.activate()
        Thread.sleep(forTimeInterval: 0.35)

        let source = CGEventSource(stateID: .hidSystemState)
        let keyCodeR: CGKeyCode = 15 // ANSI 'R'
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCodeR, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCodeR, keyDown: false)
        down?.flags = .maskControl
        up?.flags = .maskControl
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        return "triggered Ctrl+R in Android Studio."
    }

    private static func findAndroidStudioApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { app in
            let bundleId = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            return bundleId.hasPrefix("com.google.android.studio") || name.contains("android studio")
        }
    }
}

// MARK: - App State & UI

@MainActor
final class AppState: ObservableObject {
    @Published var projectPath: String = UserDefaults.standard.string(forKey: "projectPath") ?? ""
    @Published var recentPaths: [String] = UserDefaults.standard.stringArray(forKey: "recentPaths") ?? []
    @Published var inputText: String = ""
    @Published var runAfterApply: Bool = UserDefaults.standard.object(forKey: "runAfterApply") as? Bool ?? true
    @Published var logs: [String] = ["ready. paste edits to patch+run, or paste a 'need files:' request to copy files."]
    @Published var hasError: Bool = false
    @Published var lastBackups: [FileBackup] = []
    @Published var accessibilityGranted: Bool = AndroidStudioRunner.isAccessibilityTrusted(prompt: false)

    func pickProjectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select your Android project root folder"
        if panel.runModal() == .OK, let url = panel.url {
            setProjectPath(url.path)
        }
    }

    func setProjectPath(_ path: String) {
        projectPath = path
        UserDefaults.standard.set(path, forKey: "projectPath")
        var updated = recentPaths.filter { $0 != path }
        updated.insert(path, at: 0)
        recentPaths = Array(updated.prefix(6))
        UserDefaults.standard.set(recentPaths, forKey: "recentPaths")
    }

    func pasteFromClipboardAndProcess() {
        guard let clip = NSPasteboard.general.string(forType: .string), !clip.isEmpty else {
            hasError = true
            logs = ["clipboard does not contain text."]
            return
        }
        inputText = clip

        let requestedFiles = PatchEngine.parseFileRequest(clip)
        if !requestedFiles.isEmpty {
            copyFiles(queries: requestedFiles)
        } else {
            apply(dryRun: false)
        }
    }

    func copyFilesFromTextOrClipboard() {
        if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let clip = NSPasteboard.general.string(forType: .string),
           !clip.isEmpty {
            inputText = clip
        }

        let requestedFiles = PatchEngine.parseFileRequest(inputText)
        guard !requestedFiles.isEmpty else {
            hasError = true
            logs = ["no requested files found. paste a 'need files:' block or a share request first."]
            return
        }
        copyFiles(queries: requestedFiles)
    }

    func processText(dryRun: Bool) {
        if !dryRun {
            let requestedFiles = PatchEngine.parseFileRequest(inputText)
            if !requestedFiles.isEmpty {
                copyFiles(queries: requestedFiles)
                return
            }
        }
        apply(dryRun: dryRun)
    }

    private func copyFiles(queries: [String]) {
        hasError = false
        guard let rootURL = validatedProjectRoot() else { return }

        do {
            let report = try PatchEngine.gatherContextFiles(queries: queries, projectRoot: rootURL)
            if report.includedPaths.isEmpty {
                hasError = true
                logs = ["none of the requested files were found: \(report.missingQueries.joined(separator: ", "))"]
                return
            }

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report.clipboardText, forType: .string)

            let byteCount = report.clipboardText.utf8.count
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
            var outLogs = ["copied \(report.includedPaths.count) file(s) to clipboard (\(sizeText)) — cmd+v in AI Studio:"]
            outLogs.append(contentsOf: report.includedPaths.map { "  + \($0)" })
            if !report.missingQueries.isEmpty {
                hasError = true
                outLogs.append("warning — not found: \(report.missingQueries.joined(separator: ", "))")
            }
            logs = outLogs
        } catch {
            hasError = true
            logs = [error.localizedDescription]
        }
    }

    func apply(dryRun: Bool) {
        hasError = false
        UserDefaults.standard.set(runAfterApply, forKey: "runAfterApply")
        accessibilityGranted = AndroidStudioRunner.isAccessibilityTrusted(prompt: false)

        guard let rootURL = validatedProjectRoot() else { return }

        do {
            let ops = try PatchEngine.parse(inputText)
            let report = try PatchEngine.apply(ops: ops, projectRoot: rootURL, dryRun: dryRun)
            var outLogs = report.logs
            if !dryRun {
                lastBackups = report.backups
                if runAfterApply {
                    let runMsg = AndroidStudioRunner.activateAndRun()
                    outLogs.append(runMsg)
                    accessibilityGranted = AndroidStudioRunner.isAccessibilityTrusted(prompt: false)
                }
            }
            logs = outLogs
        } catch {
            hasError = true
            logs = [error.localizedDescription]
        }
    }

    private func validatedProjectRoot() -> URL? {
        guard !projectPath.isEmpty else {
            hasError = true
            logs = ["select an Android project folder first."]
            return nil
        }

        let rootURL = URL(fileURLWithPath: projectPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            hasError = true
            logs = ["project folder does not exist: \(projectPath)"]
            return nil
        }
        return rootURL
    }

    func undoLastApply() {
        guard !lastBackups.isEmpty else { return }
        let rootURL = URL(fileURLWithPath: projectPath)
        do {
            let undone = try PatchEngine.undo(lastBackups, projectRoot: rootURL)
            lastBackups = []
            hasError = false
            logs = undone
        } catch {
            hasError = true
            logs = ["undo failed: \(error.localizedDescription)"]
        }
    }

    func refreshAccessibility() {
        accessibilityGranted = AndroidStudioRunner.isAccessibilityTrusted(prompt: true)
    }
}

struct ContentView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Project:")
                    .fontWeight(.medium)
                Text(state.projectPath.isEmpty ? "No folder selected" : state.projectPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(state.projectPath.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !state.recentPaths.isEmpty {
                    Menu("Recent") {
                        ForEach(state.recentPaths, id: \.self) { path in
                            Button(path) { state.setProjectPath(path) }
                        }
                    }
                    .fixedSize()
                }

                Button("Choose Folder...") {
                    state.pickProjectFolder()
                }
            }

            HStack(spacing: 12) {
                Toggle("Run in Android Studio (Ctrl+R)", isOn: $state.runAfterApply)
                    .onChange(of: state.runAfterApply) { _, newVal in
                        UserDefaults.standard.set(newVal, forKey: "runAfterApply")
                    }

                Spacer()

                Button {
                    state.refreshAccessibility()
                } label: {
                    Label(
                        state.accessibilityGranted ? "Accessibility Ready" : "Enable Accessibility",
                        systemImage: state.accessibilityGranted ? "checkmark.shield.fill" : "exclamationmark.shield"
                    )
                    .foregroundStyle(state.accessibilityGranted ? .green : .orange)
                }
                .buttonStyle(.borderless)
            }

            TextEditor(text: $state.inputText)
                .font(.system(.body, design: .monospaced))
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            HStack(spacing: 10) {
                Button("Paste, Apply & Run") {
                    state.pasteFromClipboardAndProcess()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Button("Apply Text") {
                    state.processText(dryRun: false)
                }
                .keyboardShortcut(.return, modifiers: [.command])

                Button("Copy Files") {
                    state.copyFilesFromTextOrClipboard()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Button("Dry Run") {
                    state.processText(dryRun: true)
                }

                Spacer()

                Button("Undo Last") {
                    state.undoLastApply()
                }
                .disabled(state.lastBackups.isEmpty)

                Button("Clear") {
                    state.inputText = ""
                }
                .disabled(state.inputText.isEmpty)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(state.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(state.hasError ? .red : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(height: 135)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(14)
        .frame(minWidth: 740, minHeight: 540)
    }
}

@main
struct AIStudioPatcherApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("AI Studio Patcher") {
            ContentView(state: state)
        }
    }
}
