import XCTest
@testable import CodeIsland
import CodeIslandCore

final class Wave2FeaturesTests: XCTestCase {

    // MARK: - 1. Tool Trajectory & Session History

    func testToolTrajectorySummarizesConsecutiveRunsAndFailures() {
        let now = Date()
        let entries: [ToolHistoryEntry] = [
            ToolHistoryEntry(tool: "Read", description: "AppState.swift", timestamp: now, success: true, agentType: nil),
            ToolHistoryEntry(tool: "Grep", description: "showClaudeQuota", timestamp: now, success: true, agentType: nil),
            ToolHistoryEntry(tool: "Edit", description: "NotchPanelView.swift", timestamp: now, success: true, agentType: nil),
            ToolHistoryEntry(tool: "Edit", description: "SettingsView.swift", timestamp: now, success: false, agentType: nil),
            ToolHistoryEntry(tool: "Edit", description: "L10n.swift", timestamp: now, success: true, agentType: nil),
            ToolHistoryEntry(tool: "Bash", description: "swift build", timestamp: now, success: true, agentType: nil),
        ]

        let groups = ToolTrajectoryBuilder.summarize(entries)
        XCTAssertEqual(groups.map(\.pillLabel), ["Read", "Grep", "Edit ×3", "Bash"])
        XCTAssertTrue(groups[0].allSucceeded)
        XCTAssertEqual(groups[2].failureCount, 1)
        XCTAssertFalse(groups[2].allSucceeded)
        XCTAssertEqual(groups[2].latestDescription, "L10n.swift")
        XCTAssertEqual(
            ToolTrajectoryBuilder.compactChainText(entries),
            "Read → Grep → Edit ×3 ! → Bash"
        )
    }

    func testSessionSnapshotPreservesRecentMessagesCapWhileKeepingExtendedHistory() {
        var snapshot = SessionSnapshot()
        for idx in 1...10 {
            snapshot.addRecentMessage(ChatMessage(isUser: idx % 2 == 1, text: "msg-\(idx)"))
        }
        XCTAssertEqual(snapshot.recentMessages.count, 3)
        XCTAssertEqual(snapshot.recentMessages.map(\.text), ["msg-8", "msg-9", "msg-10"])
        XCTAssertEqual(snapshot.messageHistory.count, 10)
        XCTAssertEqual(snapshot.messageHistory.first?.text, "msg-1")
        XCTAssertEqual(snapshot.messageHistory.last?.text, "msg-10")
    }

    // MARK: - 2. Quota Threshold Alerts & Pace

    func testQuotaThresholdAlertTrackerFiresOncePerThresholdAndRearmsOnReset() {
        var tracker = QuotaThresholdAlertTracker()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let reset1 = now.addingTimeInterval(3 * 3600)

        func sample(_ pct: Double, reset: Date) -> [QuotaThresholdAlertTracker.WindowSample] {
            [.init(
                providerId: "claude",
                providerName: "Claude",
                windowKey: "session",
                windowLabel: "5h",
                percent: pct,
                resetsAt: reset
            )]
        }

        // Below 80% -> no alert
        XCTAssertTrue(tracker.evaluate(samples: sample(65, reset: reset1), now: now).isEmpty)

        // Crosses 80% -> warning fires once
        let warn = tracker.evaluate(samples: sample(81, reset: reset1), now: now)
        XCTAssertEqual(warn.count, 1)
        XCTAssertEqual(warn.first?.severity, .warning)

        // Stays in 80-89% -> deduplicated
        XCTAssertTrue(tracker.evaluate(samples: sample(85, reset: reset1), now: now).isEmpty)

        // Crosses 90% -> critical fires once
        let crit = tracker.evaluate(samples: sample(91, reset: reset1), now: now)
        XCTAssertEqual(crit.count, 1)
        XCTAssertEqual(crit.first?.severity, .critical)

        // Stays >= 90% -> deduplicated
        XCTAssertTrue(tracker.evaluate(samples: sample(96, reset: reset1), now: now).isEmpty)

        // Window rolls over -> re-arms and jumps straight to 92% -> fires only critical
        let reset2 = reset1.addingTimeInterval(5 * 3600)
        let rollover = tracker.evaluate(samples: sample(92, reset: reset2), now: reset1.addingTimeInterval(600))
        XCTAssertEqual(rollover.count, 1)
        XCTAssertEqual(rollover.first?.severity, .critical)
    }

    func testQuotaPaceCalculatorComputesAheadAndExhaustion() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let windowSeconds: TimeInterval = 5 * 3600
        // 50% elapsed (2.5h remaining), 80% used -> +30 pts ahead
        let resetsAt = now.addingTimeInterval(2.5 * 3600)
        let pace = QuotaPaceCalculator.pace(
            percent: 80,
            resetsAt: resetsAt,
            windowSeconds: windowSeconds,
            now: now
        )
        XCTAssertNotNil(pace)
        XCTAssertEqual(pace?.tone, .ahead)
        XCTAssertEqual(pace?.points ?? 0, 30, accuracy: 0.5)
        XCTAssertNotNil(pace?.exhaustsIn)
    }

    // MARK: - 3. Three-State Intent & Hooks Health Inspector

    func testThreeStateHookIntentMigrationAndPersistence() throws {
        let suiteName = "Wave2HookIntentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Untouched by default -> enabled
        XCTAssertEqual(ConfigInstaller.hookIntent(for: "codex", defaults: defaults), .untouched)
        XCTAssertTrue(ConfigInstaller.isEnabled(source: "codex", defaults: defaults))

        // Legacy cli_enabled = false migrates cleanly to .uninstalled
        defaults.set(false, forKey: "cli_enabled_gemini")
        XCTAssertEqual(ConfigInstaller.hookIntent(for: "gemini", defaults: defaults), .uninstalled)
        XCTAssertFalse(ConfigInstaller.isEnabled(source: "gemini", defaults: defaults))

        // Explicit .uninstalled persists and stays disabled
        ConfigInstaller.setHookIntent(.uninstalled, for: "codex", defaults: defaults)
        XCTAssertEqual(ConfigInstaller.hookIntent(for: "codex", defaults: defaults), .uninstalled)
        XCTAssertFalse(ConfigInstaller.isEnabled(source: "codex", defaults: defaults))
        XCTAssertEqual(defaults.object(forKey: "cli_enabled_codex") as? Bool, false)

        // Explicit .installed re-enables
        ConfigInstaller.setHookIntent(.installed, for: "codex", defaults: defaults)
        XCTAssertEqual(ConfigInstaller.hookIntent(for: "codex", defaults: defaults), .installed)
        XCTAssertTrue(ConfigInstaller.isEnabled(source: "codex", defaults: defaults))
    }

    func testHookHealthInspectorDetectsBridgePermissionsAndJSONValidity() throws {
        let fm = FileManager.default
        let tempDir = NSTemporaryDirectory() + "codeisland-health-\(UUID().uuidString)"
        try fm.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tempDir) }

        let bridge = tempDir + "/codeisland-bridge"
        let script = tempDir + "/codeisland-hook.sh"

        // Missing files -> error
        let missingReport = HookHealthInspector.inspectBridgeAndScript(
            bridgePath: bridge,
            scriptPath: script,
            expectedVersion: 6,
            fm: fm
        )
        XCTAssertEqual(missingReport.severity, .error)
        XCTAssertTrue(missingReport.canAutoFix)

        // Create executable bridge (0700) and outdated script (0700) -> warning
        fm.createFile(atPath: bridge, contents: Data("#!/bin/sh\n".utf8))
        fm.createFile(atPath: script, contents: Data("#!/bin/sh\n# CodeIsland hook v3\n".utf8))
        chmod(bridge, 0o700)
        chmod(script, 0o700)

        let outdatedReport = HookHealthInspector.inspectBridgeAndScript(
            bridgePath: bridge,
            scriptPath: script,
            expectedVersion: 6,
            fm: fm
        )
        XCTAssertEqual(outdatedReport.severity, .warning)

        // Update script to v6 -> ok
        fm.createFile(atPath: script, contents: Data("#!/bin/sh\n# CodeIsland hook v6\n".utf8))
        chmod(script, 0o700)
        let okReport = HookHealthInspector.inspectBridgeAndScript(
            bridgePath: bridge,
            scriptPath: script,
            expectedVersion: 6,
            fm: fm
        )
        XCTAssertEqual(okReport.severity, .ok)

        // JSON validity check
        let validJSON = tempDir + "/valid.json"
        let brokenJSON = tempDir + "/broken.json"
        fm.createFile(atPath: validJSON, contents: Data("{\"hooks\": {}}".utf8))
        fm.createFile(atPath: brokenJSON, contents: Data("{\"hooks\": {".utf8))

        let jsonReport = HookHealthInspector.inspectJSONFiles(
            [("ValidCLI", validJSON), ("BrokenCLI", brokenJSON)],
            fm: fm
        )
        XCTAssertEqual(jsonReport.severity, .error)
        XCTAssertEqual(jsonReport.affectedPaths, [brokenJSON])
        XCTAssertFalse(jsonReport.canAutoFix)
    }

    func testHookHealthInspectorDetectsLegacyAndDuplicateEntries() {
        let clean: [String: Any] = [
            "PreToolUse": [
                ["hooks": [["type": "command", "command": "~/.codeisland/codeisland-hook.sh"]]]
            ]
        ]
        XCTAssertFalse(HookHealthInspector.hasLegacyOrDuplicateHookEntries(in: clean))

        let legacy: [String: Any] = [
            "PreToolUse": [
                ["hooks": [["type": "command", "command": "~/.claude/hooks/vibenotch-hook.sh"]]]
            ]
        ]
        XCTAssertTrue(HookHealthInspector.hasLegacyOrDuplicateHookEntries(in: legacy))

        let duplicate: [String: Any] = [
            "PreToolUse": [
                ["hooks": [["type": "command", "command": "~/.codeisland/codeisland-hook.sh"]]],
                ["hooks": [["type": "command", "command": "~/.codeisland/codeisland-bridge"]]],
            ]
        ]
        XCTAssertTrue(HookHealthInspector.hasLegacyOrDuplicateHookEntries(in: duplicate))
    }
}
