import Foundation

/// Evaluates whether a shell tool invocation contains potentially dangerous or
/// irreversible commands so the approval card can surface an immediate risk badge.
enum BashCommandRisk {
    enum Severity: Int, Comparable {
        case none = 0
        case caution = 1
        case high = 2

        static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Assessment: Equatable {
        let severity: Severity
        let reasonKey: String
        let matchedToken: String
    }

    private static let shellToolNames: Set<String> = [
        "bash", "exec_command", "run_command", "shell", "write_stdin"
    ]

    static func assess(tool: String, toolInput: [String: Any]?) -> Assessment? {
        guard shellToolNames.contains(tool.lowercased()) else { return nil }
        let rawCommand = (toolInput?["command"] as? String)
            ?? (toolInput?["cmd"] as? String)
            ?? ""
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return nil }
        return assessCommand(command)
    }

    static func assessCommand(_ command: String) -> Assessment? {
        let lower = command.lowercased()

        // High risk checks (priority order)
        if let matched = matchForceDelete(lower) {
            return Assessment(severity: .high, reasonKey: "risk_force_delete", matchedToken: matched)
        }
        if let matched = matchRemoteExec(lower) {
            return Assessment(severity: .high, reasonKey: "risk_remote_exec", matchedToken: matched)
        }
        if let matched = matchDestructiveDiskOrDB(lower) {
            return Assessment(severity: .high, reasonKey: "risk_data_loss", matchedToken: matched)
        }
        if let matched = matchDestructiveGit(lower) {
            return Assessment(severity: .high, reasonKey: "risk_git_destructive", matchedToken: matched)
        }

        // Caution checks
        if let matched = matchRegex(lower, pattern: #"(^|[;&|\s])(sudo|doas)\s|(^|[;&|\s])su\s+-"#) {
            return Assessment(severity: .caution, reasonKey: "risk_elevated_priv", matchedToken: matched)
        }
        if let matched = matchRegex(lower, pattern: #"\b(chmod|chown)\s+(-[a-zA-Z]*R[a-zA-Z]*\b|777\b)"#) {
            return Assessment(severity: .caution, reasonKey: "risk_perm_change", matchedToken: matched)
        }
        if let matched = matchRegex(lower, pattern: #"\b(kill\s+-9|killall\s+|pkill\s+)"#) {
            return Assessment(severity: .caution, reasonKey: "risk_process_kill", matchedToken: matched)
        }
        if let matched = matchRegex(lower, pattern: #"\bgit\s+(push\b[^\n;|&]*--force-with-lease|checkout\s+--\s+\.|restore\s+(\.|--worktree))"#) {
            return Assessment(severity: .caution, reasonKey: "risk_git_caution", matchedToken: matched)
        }

        return nil
    }

    private static func matchForceDelete(_ lower: String) -> String? {
        if let m = matchRegex(lower, pattern: #"(^|[;&|\s])rm\s+[^\n;|&]*(-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r)\b"#) {
            return m
        }
        if let m = matchRegex(lower, pattern: #"(^|[;&|\s])rm\s+[^\n;|&]*-r\b[^\n;|&]*-f\b|(^|[;&|\s])rm\s+[^\n;|&]*-f\b[^\n;|&]*-r\b"#) {
            return m
        }
        if let m = matchRegex(lower, pattern: #"(^|[;&|\s])rm\s+[^\n;|&]*(\s(/|~|\*)(\s|$))"#) {
            return m
        }
        return nil
    }

    private static func matchRemoteExec(_ lower: String) -> String? {
        matchRegex(lower, pattern: #"\b(curl|wget)\b[^\n|]*\|\s*(sudo\s+)?(sh|bash|zsh)\b"#)
    }

    private static func matchDestructiveDiskOrDB(_ lower: String) -> String? {
        matchRegex(lower, pattern: #"\b(dd\s+if=|mkfs(\.[a-z0-9]+)?\b|diskutil\s+erase|drop\s+(table|database)\b|truncate\s+table\b)"#)
    }

    private static func matchDestructiveGit(_ lower: String) -> String? {
        if lower.contains("git "), lower.contains("push") {
            let withoutLease = lower.replacingOccurrences(of: "--force-with-lease", with: "")
            if let m = matchRegex(withoutLease, pattern: #"\bgit\s+push\b[^\n;|&]*(\s--force\b|\s-f\b)"#) {
                return m
            }
        }
        return matchRegex(lower, pattern: #"\bgit\s+(reset\s+--hard|clean\s+[^\n;|&]*-[a-zA-Z]*f)"#)
    }

    private static func matchRegex(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else { return nil }
        return String(text[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A single rendered line inside an `Edit` or `Write` approval preview.
struct ApprovalDiffLine: Identifiable, Equatable {
    enum Kind: Equatable {
        case context
        case removed
        case added
    }

    let id: Int
    let kind: Kind
    let text: String
}

/// Summary and capped line list for `Edit` and `Write` previews.
struct ApprovalDiffSummary: Equatable {
    let lines: [ApprovalDiffLine]
    let removedCount: Int
    let addedCount: Int
    let hiddenLineCount: Int
}

/// Builds line-level LCS diffs for `Edit` and structured previews for `Write`.
enum ApprovalDiffBuilder {
    static func buildEditDiff(
        oldString: String?,
        newString: String?,
        maxRenderedLines: Int = 80
    ) -> ApprovalDiffSummary {
        let oldLines = splitLines(oldString)
        let newLines = splitLines(newString)

        guard !oldLines.isEmpty || !newLines.isEmpty else {
            return ApprovalDiffSummary(lines: [], removedCount: 0, addedCount: 0, hiddenLineCount: 0)
        }

        if oldLines.isEmpty {
            return buildAddedLines(newLines, maxRenderedLines: maxRenderedLines)
        }
        if newLines.isEmpty {
            return buildRemovedLines(oldLines, maxRenderedLines: maxRenderedLines)
        }

        let diff = newLines.difference(from: oldLines)
        var removedOffsets = Set<Int>()
        var insertedOffsets = Set<Int>()

        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedOffsets.insert(offset)
            case .insert(let offset, _, _):
                insertedOffsets.insert(offset)
            }
        }

        // Fast path when inputs are identical
        if removedOffsets.isEmpty && insertedOffsets.isEmpty {
            let cap = max(1, maxRenderedLines)
            let shown = oldLines.prefix(cap).enumerated().map { idx, text in
                ApprovalDiffLine(id: idx, kind: .context, text: text)
            }
            return ApprovalDiffSummary(
                lines: shown,
                removedCount: 0,
                addedCount: 0,
                hiddenLineCount: max(0, oldLines.count - shown.count)
            )
        }

        // Pair unchanged anchors between oldLines and newLines in order so
        // removals always precede insertions within each changed hunk.
        var anchors: [(oldIdx: Int, newIdx: Int)] = []
        var oi = 0
        var ni = 0
        while oi < oldLines.count && ni < newLines.count {
            if removedOffsets.contains(oi) {
                oi += 1
            } else if insertedOffsets.contains(ni) {
                ni += 1
            } else {
                anchors.append((oi, ni))
                oi += 1
                ni += 1
            }
        }

        // Determine which unchanged anchors sit adjacent to a change (±1 line)
        // so large unchanged stretches stay compact while preserving context.
        var rawLines: [(kind: ApprovalDiffLine.Kind, text: String)] = []
        var prevOld = 0
        var prevNew = 0

        for (aOld, aNew) in anchors {
            for idx in prevOld..<aOld {
                rawLines.append((.removed, oldLines[idx]))
            }
            for idx in prevNew..<aNew {
                rawLines.append((.added, newLines[idx]))
            }
            rawLines.append((.context, oldLines[aOld]))
            prevOld = aOld + 1
            prevNew = aNew + 1
        }
        for idx in prevOld..<oldLines.count {
            rawLines.append((.removed, oldLines[idx]))
        }
        for idx in prevNew..<newLines.count {
            rawLines.append((.added, newLines[idx]))
        }

        // Keep only changed lines plus up to 1 line of surrounding context when
        // the total exceeds maxRenderedLines or when there are long context runs.
        var keptIndices = Set<Int>()
        for i in rawLines.indices where rawLines[i].kind != .context {
            keptIndices.insert(i)
            if i > 0 { keptIndices.insert(i - 1) }
            if i + 1 < rawLines.count { keptIndices.insert(i + 1) }
        }

        let filtered: [(kind: ApprovalDiffLine.Kind, text: String)]
        if rawLines.count <= 12 {
            filtered = rawLines
        } else {
            filtered = rawLines.indices.filter { keptIndices.contains($0) }.map { rawLines[$0] }
        }

        let cap = max(1, maxRenderedLines)
        let shown = filtered.prefix(cap).enumerated().map { idx, entry in
            ApprovalDiffLine(id: idx, kind: entry.kind, text: entry.text)
        }
        return ApprovalDiffSummary(
            lines: shown,
            removedCount: removedOffsets.count,
            addedCount: insertedOffsets.count,
            hiddenLineCount: max(0, filtered.count - shown.count)
        )
    }

    static func buildWritePreview(
        content: String,
        maxRenderedLines: Int = 60
    ) -> ApprovalDiffSummary {
        let lines = splitLines(content)
        return buildAddedLines(lines, maxRenderedLines: maxRenderedLines)
    }

    private static func buildAddedLines(
        _ lines: [String],
        maxRenderedLines: Int
    ) -> ApprovalDiffSummary {
        let cap = max(1, maxRenderedLines)
        let shown = lines.prefix(cap).enumerated().map { idx, text in
            ApprovalDiffLine(id: idx, kind: .added, text: text)
        }
        return ApprovalDiffSummary(
            lines: shown,
            removedCount: 0,
            addedCount: lines.count,
            hiddenLineCount: max(0, lines.count - shown.count)
        )
    }

    private static func buildRemovedLines(
        _ lines: [String],
        maxRenderedLines: Int
    ) -> ApprovalDiffSummary {
        let cap = max(1, maxRenderedLines)
        let shown = lines.prefix(cap).enumerated().map { idx, text in
            ApprovalDiffLine(id: idx, kind: .removed, text: text)
        }
        return ApprovalDiffSummary(
            lines: shown,
            removedCount: lines.count,
            addedCount: 0,
            hiddenLineCount: max(0, lines.count - shown.count)
        )
    }

    private static func splitLines(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        var lines = raw.components(separatedBy: "\n")
        if lines.last == "", lines.count > 1 {
            lines.removeLast()
        }
        return lines
    }
}
