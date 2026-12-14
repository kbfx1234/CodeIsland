import AppKit
import ApplicationServices
import CodeIslandCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shell-Safe File Drop Formatting

enum NotchFileDropFormatter {
    private static let safeChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_.-~:+@="
    )

    /// Formats a file path so it can be pasted directly into any shell or AI CLI
    /// prompt without breaking on spaces or shell metacharacters.
    static func formatPath(_ rawPath: String) -> String {
        guard !rawPath.isEmpty else { return "" }
        let needsQuoting = rawPath.unicodeScalars.contains { !safeChars.contains($0) }
        guard needsQuoting else { return rawPath }
        let escaped = rawPath.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    static func formatPaths(_ urls: [URL]) -> String {
        urls.map { formatPath($0.path) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - File & Screenshot Drop Handler

enum NotchFileDropHandler {
    static let supportedTypes: [UTType] = [.fileURL, .png, .tiff, .image]

    /// Extracts file URLs from drag providers, materializing raw dragged images
    /// (e.g. screenshots or browser images) into temporary PNG files so agents
    /// receive a real readable file path.
    static func extractFileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if let fileURL = await loadFileURL(from: provider) {
                urls.append(fileURL)
            } else if let imageURL = await materializeDroppedImage(from: provider) {
                urls.append(imageURL)
            }
        }
        return urls
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let str = String(data: data, encoding: .utf8),
                          let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func materializeDroppedImage(from provider: NSItemProvider) async -> URL? {
        let imageType: UTType?
        if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier) {
            imageType = .png
        } else if provider.hasItemConformingToTypeIdentifier(UTType.tiff.identifier) {
            imageType = .tiff
        } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            imageType = .image
        } else {
            imageType = nil
        }
        guard let imageType else { return nil }

        let rawData: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: imageType.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        guard let rawData, !rawData.isEmpty else { return nil }

        let pngData: Data
        if imageType == .png {
            pngData = rawData
        } else if let image = NSImage(data: rawData),
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let converted = rep.representation(using: .png, properties: [:]) {
            pngData = converted
        } else {
            return nil
        }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("codeisland-drops", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let shortId = UUID().uuidString.prefix(6)
        let target = dir.appendingPathComponent("screenshot-\(stamp)-\(shortId).png")
        do {
            try pngData.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    /// Delivers dropped file path(s) to the target session: writes shell-safe
    /// path(s) to the clipboard, activates the session's terminal, and pastes
    /// directly when Accessibility permission is already granted.
    @MainActor
    static func deliver(
        urls: [URL],
        to session: SessionSnapshot,
        sessionId: String,
        appState: AppState
    ) {
        let formatted = NotchFileDropFormatter.formatPaths(urls)
        guard !formatted.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)

        let targetName = session.displayName
        let didActivate = session.canJumpFromNotch && !session.isRemote
        if didActivate {
            TerminalActivator.activate(session: session, sessionId: sessionId)
        }

        let canAutoPaste = didActivate && AXIsProcessTrusted()
        if canAutoPaste {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                postCommandV()
            }
        }

        let l10n = L10n.shared
        let summary: String
        if urls.count == 1 {
            let fileName = urls[0].lastPathComponent
            summary = canAutoPaste
                ? String(format: l10n["drop_sent_pasted_single"], fileName, targetName)
                : String(format: l10n["drop_sent_copied_single"], fileName, targetName)
        } else {
            summary = canAutoPaste
                ? String(format: l10n["drop_sent_pasted_multi"], urls.count, targetName)
                : String(format: l10n["drop_sent_copied_multi"], urls.count, targetName)
        }
        appState.showDropFeedback(summary)
    }

    private static func postCommandV() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let vKeyCode: CGKeyCode = 9 // ANSI 'V'
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Drop Banners

struct NotchDropBanner: View {
    let text: String
    let isFeedback: Bool

    private var accent: Color {
        isFeedback
            ? Color(red: 0.42, green: 0.88, blue: 0.58)
            : Color(red: 0.45, green: 0.78, blue: 1.0)
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: isFeedback ? "checkmark.circle.fill" : "arrow.down.doc.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(accent)
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(accent.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(accent.opacity(0.36), style: StrokeStyle(lineWidth: 0.8, dash: isFeedback ? [] : [4, 3]))
                )
        )
        .padding(.horizontal, 8)
        .padding(.top, 5)
        .padding(.bottom, 2)
    }
}

// MARK: - Question Quick Replies & Native Dictation

enum QuestionQuickReplyPresets {
    static let keys: [String] = [
        "quick_reply_continue",
        "quick_reply_run_tests",
        "quick_reply_plan_first",
        "quick_reply_go_ahead",
        "quick_reply_skip_step",
    ]

    static func phrases(l10n: L10n = .shared) -> [String] {
        keys.map { l10n[$0] }
    }
}

/// Compact horizontal strip of high-frequency coding replies shown below the
/// Question Card's free-text input field.
struct QuestionQuickReplyStrip: View {
    let onInsert: (String) -> Void
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(QuestionQuickReplyPresets.phrases(l10n: l10n), id: \.self) { phrase in
                    Button {
                        onInsert(phrase)
                    } label: {
                        Text(phrase)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.76))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(Color.white.opacity(0.08))
                            )
                            .overlay(
                                Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 1)
        }
    }
}

/// Triggers macOS native Dictation directly into the currently focused field.
struct NativeDictationButton: View {
    let onPrepareFocus: () -> Void
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        Button {
            onPrepareFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil)
            }
        } label: {
            Image(systemName: "mic.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.white.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(l10n["question_dictation_hint"])
        .accessibilityLabel(l10n["question_dictation_hint"])
    }
}
