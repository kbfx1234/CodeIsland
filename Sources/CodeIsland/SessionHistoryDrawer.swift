import AppKit
import CodeIslandCore
import SwiftUI

/// A consecutive run of calls to the same tool inside a session's trajectory
/// (e.g. `Edit × 3`), tracking whether any call in the run failed.
struct ToolTrajectoryGroup: Identifiable, Equatable {
    let id: Int
    let tool: String
    let count: Int
    let failureCount: Int
    let latestDescription: String?

    var allSucceeded: Bool { failureCount == 0 }

    var pillLabel: String {
        count > 1 ? "\(tool) ×\(count)" : tool
    }
}

/// Pure helpers for collapsing raw `ToolHistoryEntry` arrays into a scannable
/// trajectory chain (`Read → Grep → Edit × 3 → Bash`).
enum ToolTrajectoryBuilder {
    static func summarize(_ entries: [ToolHistoryEntry]) -> [ToolTrajectoryGroup] {
        guard !entries.isEmpty else { return [] }
        var groups: [ToolTrajectoryGroup] = []
        for entry in entries {
            let normalizedTool = entry.tool.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = normalizedTool.isEmpty ? "Tool" : normalizedTool
            if let last = groups.last, last.tool == name {
                groups[groups.count - 1] = ToolTrajectoryGroup(
                    id: last.id,
                    tool: last.tool,
                    count: last.count + 1,
                    failureCount: last.failureCount + (entry.success ? 0 : 1),
                    latestDescription: entry.description ?? last.latestDescription
                )
            } else {
                groups.append(ToolTrajectoryGroup(
                    id: groups.count,
                    tool: name,
                    count: 1,
                    failureCount: entry.success ? 0 : 1,
                    latestDescription: entry.description
                ))
            }
        }
        return groups
    }

    static func compactChainText(_ entries: [ToolHistoryEntry], maxGroups: Int = 8) -> String {
        let groups = summarize(entries)
        guard !groups.isEmpty else { return "" }
        let tail = groups.suffix(max(1, maxGroups))
        let prefix = groups.count > tail.count ? "… → " : ""
        return prefix + tail.map { group in
            let suffix = group.allSucceeded ? "" : " !"
            return group.pillLabel + suffix
        }.joined(separator: " → ")
    }
}

/// Resolves the richest available conversation history for a session drawer.
enum SessionHistoryMessages {
    static func resolve(
        session: SessionSnapshot,
        transcriptMessages: [ChatMessage] = []
    ) -> [ChatMessage] {
        var result: [ChatMessage]
        if transcriptMessages.count >= max(session.messageHistory.count, session.recentMessages.count),
           !transcriptMessages.isEmpty {
            result = transcriptMessages
        } else if session.messageHistory.count >= session.recentMessages.count,
                  !session.messageHistory.isEmpty {
            result = session.messageHistory
        } else {
            result = session.recentMessages
        }

        // Ensure the latest live prompt / reply is never missing when a transcript
        // hasn't flushed yet or a hook-only session only populated scalar fields.
        if result.isEmpty {
            if let prompt = session.lastUserPrompt, !prompt.isEmpty {
                result.append(ChatMessage(isUser: true, text: prompt))
            }
            if let reply = session.lastAssistantMessage, !reply.isEmpty {
                result.append(ChatMessage(isUser: false, text: reply))
            }
        } else if let reply = session.lastAssistantMessage, !reply.isEmpty,
                  let lastAssistant = result.last(where: { !$0.isUser }),
                  lastAssistant.text != reply {
            result.append(ChatMessage(isUser: false, text: reply))
        } else if let reply = session.lastAssistantMessage, !reply.isEmpty,
                  !result.contains(where: { !$0.isUser }) {
            result.append(ChatMessage(isUser: false, text: reply))
        }

        return result
    }

    /// Reads up to `limit` messages from a local transcript file off the main thread.
    static func loadFromTranscript(
        path: String?,
        source: String,
        isRemote: Bool,
        limit: Int = 16
    ) async -> [ChatMessage] {
        guard !isRemote, let path, !path.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            if source == "cursor" || source == "cursor-cli" {
                return CursorDiscovery.readRecentFromCursorTranscript(path: path, limit: limit).1
            } else if source == "codex" {
                return CodexDiscovery.readRecentFromCodexTranscript(path: path, limit: limit).1
            } else {
                return ClaudeDiscovery.readRecentFromTranscript(path: path, limit: limit).1
            }
        }.value
    }
}

/// Inline expandable drawer rendered inside `SessionCard` showing the session's
/// recent tool-call trajectory (`Read → Grep → Edit × 3 → Bash`) and full
/// uncapped Markdown reply history.
struct SessionHistoryDrawerView: View {
    enum Tab: String {
        case tools
        case replies
    }

    let session: SessionSnapshot
    let fontSize: CGFloat
    @ObservedObject private var l10n = L10n.shared
    @State private var selectedTab: Tab
    @State private var loadedTranscriptMessages: [ChatMessage] = []
    @State private var copiedMessageId: UUID?

    init(session: SessionSnapshot, fontSize: CGFloat) {
        self.session = session
        self.fontSize = fontSize
        let initialTab: Tab = !session.toolHistory.isEmpty ? .tools : .replies
        _selectedTab = State(initialValue: initialTab)
    }

    private var messages: [ChatMessage] {
        SessionHistoryMessages.resolve(
            session: session,
            transcriptMessages: loadedTranscriptMessages
        )
    }

    private var trajectoryGroups: [ToolTrajectoryGroup] {
        ToolTrajectoryBuilder.summarize(session.toolHistory)
    }

    private var failureCount: Int {
        session.toolHistory.reduce(0) { $0 + ($1.success ? 0 : 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            drawerHeader

            switch selectedTab {
            case .tools:
                toolsContent
            case .replies:
                repliesContent
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                )
        )
        .task(id: "\(session.transcriptPath ?? "")-\(session.lastActivity.timeIntervalSince1970)") {
            let loaded = await SessionHistoryMessages.loadFromTranscript(
                path: session.transcriptPath,
                source: session.source,
                isRemote: session.isRemote,
                limit: 16
            )
            if !loaded.isEmpty {
                loadedTranscriptMessages = loaded
            }
        }
    }

    // MARK: Header

    private var drawerHeader: some View {
        HStack(spacing: 6) {
            tabPill(
                tab: .tools,
                icon: "wrench.and.screwdriver",
                title: l10n["history_drawer_tools"],
                count: session.toolHistory.count
            )
            tabPill(
                tab: .replies,
                icon: "text.bubble",
                title: l10n["history_drawer_replies"],
                count: messages.count
            )

            Spacer(minLength: 4)

            if selectedTab == .tools {
                if failureCount > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 9))
                        Text(String(format: l10n["history_drawer_failures"], failureCount))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color(red: 1.0, green: 0.35, blue: 0.35).opacity(0.16)))
                }
                if session.totalToolCallCount > session.toolHistory.count {
                    Text(String(format: l10n["history_drawer_showing_recent"], session.toolHistory.count, session.totalToolCallCount))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.42))
                }
            }
        }
    }

    private func tabPill(tab: Tab, icon: String, title: String, count: Int) -> some View {
        let active = selectedTab == tab
        return Button {
            withAnimation(NotchAnimation.micro) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: max(9.5, fontSize - 1), weight: active ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(Color.white.opacity(active ? 0.18 : 0.08)))
                }
            }
            .foregroundStyle(active ? Color.white.opacity(0.95) : Color.white.opacity(0.55))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                Capsule().fill(active ? Color.white.opacity(0.14) : Color.white.opacity(0.04))
            )
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(active ? 0.18 : 0.06), lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Tools Tab

    @ViewBuilder
    private var toolsContent: some View {
        if session.toolHistory.isEmpty {
            Text(l10n["history_drawer_no_tools"])
                .font(.system(size: max(10, fontSize - 0.5)))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.vertical, 4)
        } else {
            // Run-length trajectory summary strip: Read → Grep → Edit ×3 → Bash
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(trajectoryGroups.enumerated()), id: \.element.id) { idx, group in
                        if idx > 0 {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.32))
                        }
                        trajectoryPill(group)
                    }
                }
                .padding(.vertical, 1)
            }

            Divider().overlay(Color.white.opacity(0.08))

            // Chronological step timeline (capped height so card stays inside panel)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(session.toolHistory.enumerated()), id: \.element.id) { idx, entry in
                        toolStepRow(index: idx + 1, entry: entry)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 1)
            }
            .frame(maxHeight: 190)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func trajectoryPill(_ group: ToolTrajectoryGroup) -> some View {
        let accent = group.allSucceeded
            ? toolTint(for: group.tool)
            : Color(red: 1.0, green: 0.42, blue: 0.42)
        return HStack(spacing: 3) {
            Circle()
                .fill(group.allSucceeded ? Color(red: 0.35, green: 0.85, blue: 0.55) : Color(red: 1.0, green: 0.4, blue: 0.4))
                .frame(width: 4.5, height: 4.5)
            Text(group.pillLabel)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(accent.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .strokeBorder(accent.opacity(0.24), lineWidth: 0.6)
                )
        )
        .help(group.latestDescription ?? group.pillLabel)
    }

    private func toolStepRow(index: Int, entry: ToolHistoryEntry) -> some View {
        let tint = entry.success ? toolTint(for: entry.tool) : Color(red: 1.0, green: 0.42, blue: 0.42)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(String(format: "%02d", index))
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.30))
                .frame(width: 15, alignment: .trailing)

            Image(systemName: entry.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 9.5))
                .foregroundStyle(entry.success
                    ? Color(red: 0.35, green: 0.85, blue: 0.55).opacity(0.9)
                    : Color(red: 1.0, green: 0.42, blue: 0.42))

            Text(entry.tool)
                .font(.system(size: max(9.5, fontSize - 1), weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .fixedSize()

            if let agentType = entry.agentType, !agentType.isEmpty {
                Text(agentType)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(red: 0.72, green: 0.62, blue: 1.0))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color(red: 0.65, green: 0.55, blue: 0.95).opacity(0.18)))
                    .lineLimit(1)
            }

            if let desc = entry.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: max(9.5, fontSize - 1), design: .monospaced))
                    .foregroundStyle(.white.opacity(entry.success ? 0.72 : 0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(desc)
            }

            Spacer(minLength: 4)

            Text(Self.shortTimeFormatter.string(from: entry.timestamp))
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.32))
                .fixedSize()
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(entry.success ? Color.clear : Color(red: 1.0, green: 0.35, blue: 0.35).opacity(0.08))
        )
    }

    // MARK: Replies Tab

    @ViewBuilder
    private var repliesContent: some View {
        if messages.isEmpty {
            Text(l10n["history_drawer_no_replies"])
                .font(.system(size: max(10, fontSize - 0.5)))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.vertical, 4)
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(messages) { msg in
                        replyRow(msg)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func replyRow(_ msg: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: msg.isUser ? "person.fill" : "sparkles")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(msg.isUser
                        ? Color(red: 0.45, green: 0.72, blue: 1.0)
                        : Color(red: 0.42, green: 0.85, blue: 0.58))
                Text(msg.isUser ? l10n["history_drawer_role_you"] : session.sourceLabel)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer(minLength: 4)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(msg.text, forType: .string)
                    copiedMessageId = msg.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        if copiedMessageId == msg.id { copiedMessageId = nil }
                    }
                } label: {
                    Image(systemName: copiedMessageId == msg.id ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9))
                        .foregroundStyle(copiedMessageId == msg.id ? Color.green : Color.white.opacity(0.42))
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(l10n["history_drawer_copy_reply"])
            }

            if msg.isUser {
                Text(msg.text)
                    .font(.system(size: fontSize))
                    .foregroundStyle(.white.opacity(0.88))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                AssistantReplyText(
                    text: msg.text,
                    fontSize: fontSize,
                    lineLimit: nil,
                    isCompletionReply: false
                )
                .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(msg.isUser
                    ? Color(red: 0.45, green: 0.72, blue: 1.0).opacity(0.08)
                    : Color.white.opacity(0.04))
        )
    }

    private func toolTint(for tool: String) -> Color {
        let lower = tool.lowercased()
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") {
            return Color(red: 0.95, green: 0.74, blue: 0.34)
        }
        if lower.contains("bash") || lower.contains("shell") || lower.contains("exec") || lower.contains("command") {
            return Color(red: 0.55, green: 0.85, blue: 0.98)
        }
        if lower.contains("read") || lower.contains("grep") || lower.contains("glob") || lower.contains("search") {
            return Color(red: 0.62, green: 0.88, blue: 0.68)
        }
        if lower.contains("agent") || lower.contains("task") {
            return Color(red: 0.76, green: 0.64, blue: 1.0)
        }
        return Color.white.opacity(0.86)
    }

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
