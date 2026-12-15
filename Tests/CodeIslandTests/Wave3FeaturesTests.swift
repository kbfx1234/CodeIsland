import XCTest
@testable import CodeIsland
import CodeIslandCore

final class Wave3FeaturesTests: XCTestCase {

    // MARK: - 1. Multi-Mascot Squad & Completion Rest Phases

    func testMascotSquadSelectionOrdersByUrgencyAndCapsAtThree() {
        let now = Date()
        var s1 = SessionSnapshot()
        s1.source = "claude"
        s1.status = .processing
        s1.lastActivity = now

        var s2 = SessionSnapshot()
        s2.source = "codex"
        s2.status = .waitingApproval
        s2.lastActivity = now.addingTimeInterval(-10)

        var s3 = SessionSnapshot()
        s3.source = "cursor"
        s3.status = .running
        s3.lastActivity = now.addingTimeInterval(-5)

        var s4 = SessionSnapshot()
        s4.source = "gemini"
        s4.status = .running
        s4.lastActivity = now.addingTimeInterval(-2)

        var s5 = SessionSnapshot()
        s5.source = "kiro"
        s5.status = .idle
        s5.lastActivity = now

        let result = MascotSquadSelection.select(
            from: ["s1": s1, "s2": s2, "s3": s3, "s4": s4, "s5": s5],
            maxVisible: 3
        )
        XCTAssertEqual(result.members.map(\.id), ["s2", "s4", "s3"])
        XCTAssertEqual(result.overflow, 1)
    }

    func testMascotRestPhaseTransitionsCelebrateRelaxNap() {
        let done = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(
            MascotRestPhase.phase(for: .running, completedAt: done, now: done.addingTimeInterval(2)),
            .none
        )
        XCTAssertEqual(
            MascotRestPhase.phase(for: .idle, completedAt: nil, now: done),
            .none
        )
        XCTAssertEqual(
            MascotRestPhase.phase(for: .idle, completedAt: done, now: done.addingTimeInterval(2)),
            .celebrating
        )
        XCTAssertEqual(
            MascotRestPhase.phase(for: .idle, completedAt: done, now: done.addingTimeInterval(15)),
            .relaxing
        )
        XCTAssertEqual(
            MascotRestPhase.phase(for: .idle, completedAt: done, now: done.addingTimeInterval(45)),
            .napping
        )
    }

    // MARK: - 2. Onboarding Auto-Present Policy

    func testOnboardingPolicyRespectsFlagsAndCompletionState() throws {
        let suiteName = "Wave3OnboardingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(
            OnboardingPolicy.shouldAutoPresent(
                defaults: defaults,
                isIsolated: true,
                isRunningTests: false,
                hasPreviewArg: false
            )
        )
        XCTAssertFalse(
            OnboardingPolicy.shouldAutoPresent(
                defaults: defaults,
                isIsolated: false,
                isRunningTests: true,
                hasPreviewArg: false
            )
        )
        defaults.set(true, forKey: SettingsKey.hasCompletedOnboarding)
        XCTAssertFalse(
            OnboardingPolicy.shouldAutoPresent(
                defaults: defaults,
                isIsolated: false,
                isRunningTests: false,
                hasPreviewArg: false
            )
        )
    }

    func testOnboardingOptOutRemovesExistingManagedHooksFromPrimaryAndExtraRoots() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("onboarding-hooks-\(UUID())")
        let primary = scratch.appendingPathComponent("primary")
        let extra = scratch.appendingPathComponent("extra")
        let defaults = DefaultsSandbox(keys: [
            ConfigInstaller.intentKey(for: "codex"), "cli_enabled_codex", ExtraConfigDirs.preferenceKey,
        ])
        let savedHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
        defer {
            if let savedHome { setenv("CODEX_HOME", savedHome, 1) } else { unsetenv("CODEX_HOME") }
            defaults.restore()
            try? fm.removeItem(at: scratch)
        }
        setenv("CODEX_HOME", primary.path, 1)
        ExtraConfigDirs.save([ExtraConfigDir(cli: .codex, path: extra.path)])
        ConfigInstaller.setHookIntent(.installed, for: "codex")

        let hooks = #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"~/.codeisland/codeisland-bridge --source codex"},{"type":"command","command":"keep-my-hook"}]}]}}"#
        for directory in [primary, extra] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try hooks.write(to: directory.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        }

        XCTAssertTrue(ConfigInstaller.applyOnboardingSelection(detectedSources: ["codex"], selectedSources: []))
        XCTAssertEqual(ConfigInstaller.hookIntent(for: "codex"), .uninstalled)
        for directory in [primary, extra] {
            let remaining = try String(contentsOf: directory.appendingPathComponent("hooks.json"), encoding: .utf8)
            XCTAssertFalse(remaining.contains("codeisland-bridge"), directory.path)
            XCTAssertTrue(remaining.contains("keep-my-hook"), directory.path)
            XCTAssertTrue(remaining.contains("Bash"), directory.path)
        }
    }

    // MARK: - 3. Drag-and-Drop Path Escaping & Quick Replies

    func testFileDropFormatterEscapesSpacesAndSpecialCharacters() {
        XCTAssertEqual(
            NotchFileDropFormatter.formatPath("/Users/dev/code/App.swift"),
            "/Users/dev/code/App.swift"
        )
        XCTAssertEqual(
            NotchFileDropFormatter.formatPath("/Users/dev/My Screenshots/error (1).png"),
            "'/Users/dev/My Screenshots/error (1).png'"
        )
        XCTAssertEqual(
            NotchFileDropFormatter.formatPath("/tmp/it's broken.log"),
            "'/tmp/it'\\''s broken.log'"
        )
        let combined = NotchFileDropFormatter.formatPaths([
            URL(fileURLWithPath: "/tmp/a.txt"),
            URL(fileURLWithPath: "/tmp/file b.png"),
        ])
        XCTAssertEqual(combined, "/tmp/a.txt '/tmp/file b.png'")
    }

    func testQuickReplyPresetsResolveForAllLanguages() {
        for lang in ["en", "de", "zh", "zh-Hant", "ja", "ko", "tr"] {
            L10n.shared.language = lang
            let phrases = QuestionQuickReplyPresets.phrases(l10n: L10n.shared)
            XCTAssertEqual(phrases.count, QuestionQuickReplyPresets.keys.count)
            for phrase in phrases {
                XCTAssertFalse(phrase.isEmpty)
                XCTAssertFalse(phrase.hasPrefix("quick_reply_"), "Missing translation in \(lang): \(phrase)")
            }
        }
        L10n.shared.language = "system"
    }
}
