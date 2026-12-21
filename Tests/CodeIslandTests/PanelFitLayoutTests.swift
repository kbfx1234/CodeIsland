import AppKit
import SwiftUI
import XCTest
@testable import CodeIsland
import CodeIslandCore

/// Every expanded surface has to fit the panel window: what doesn't is cut
/// off by the window's bottom edge, out of reach. Rendered offscreen on a red
/// backdrop (PanelHost) so the panel's bottom edge can be read from pixels.
@MainActor
final class PanelFitLayoutTests: XCTestCase {
    private var sandbox: DefaultsSandbox?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        sandbox = DefaultsSandbox(keys: DefaultsSandbox.allSettingsKeys)
        MascotAnimationGate.shared.setPanelVisible(false)
    }

    override func tearDown() {
        MascotAnimationGate.shared.setPanelVisible(true)
        sandbox?.restore()
        super.tearDown()
    }

    // MARK: - Session list

    func testListScrollsByHeightNotOnlyBySessionCount() {
        let budget = SessionListMetrics.scrollHeight(maxVisibleSessions: 5)
        XCTAssertEqual(budget, 450)
        XCTAssertFalse(SessionListMetrics.needsScroll(isCompletionCard: false, sessionCount: 4, contentHeight: 300, maxVisibleSessions: 5))
        XCTAssertTrue(SessionListMetrics.needsScroll(isCompletionCard: false, sessionCount: 4, contentHeight: 620, maxVisibleSessions: 5))
        XCTAssertTrue(SessionListMetrics.needsScroll(isCompletionCard: false, sessionCount: 6, contentHeight: 0, maxVisibleSessions: 5))
        // The completion card sizes its own reply instead.
        XCTAssertFalse(SessionListMetrics.needsScroll(isCompletionCard: true, sessionCount: 6, contentHeight: 900, maxVisibleSessions: 5))
    }

    func testListScrollsWhenTheWindowIsShorterThanTheConfiguredLimit() {
        // "Unlimited" still has to scroll on a screen whose visible area is
        // shorter than the configured 99-session budget, leaving the footer
        // reachable below the cards.
        XCTAssertTrue(SessionListMetrics.needsScroll(
            isCompletionCard: false,
            sessionCount: 12,
            contentHeight: 700,
            maxVisibleSessions: 99,
            availableHeight: 680,
            footerHeight: 42
        ))
        XCTAssertFalse(SessionListMetrics.needsScroll(
            isCompletionCard: false,
            sessionCount: 4,
            contentHeight: 300,
            maxVisibleSessions: 99,
            availableHeight: 680,
            footerHeight: 42
        ))
    }

    func testAvailableHeightSubtractsChromeAndBottomMargin() {
        XCTAssertEqual(
            SessionListMetrics.availableHeight(windowHeight: 0, notchHeight: 32, isFloatingPill: false),
            0
        )
        XCTAssertEqual(
            SessionListMetrics.availableHeight(windowHeight: 510, notchHeight: 32, isFloatingPill: false),
            510 - 32.5 - SessionListMetrics.windowBottomMargin
        )
        XCTAssertEqual(
            SessionListMetrics.availableHeight(windowHeight: 510, notchHeight: 32, isFloatingPill: true),
            510 - 37.5 - SessionListMetrics.windowBottomMargin
        )
    }

    func testSingleSessionPanelHugsItsContentInsteadOfFillingWindow() throws {
        // A GeometryReader around the session list used to stretch the black
        // island all the way to the bottom of the panel window, leaving a big
        // empty black block underneath the quota footer when only one card is shown.
        let state = AppState()
        var usage = ClaudeUsageTotals()
        usage.outputTokens = 96_000
        state.claudeUsage = ClaudeUsageScanner.Snapshot(last5h: usage, today: usage, hourlyOutputTokens: [1, 2, 3], scannedAt: Date())
        var s = SessionSnapshot(startTime: Date().addingTimeInterval(-600))
        s.source = "codex"
        s.cwd = "/Users/dev/code/JIRA-system"
        s.status = .running
        s.lastUserPrompt = "Check token panel layout"
        state.sessions = ["s0": s]
        state.activeSessionId = "s0"
        state.refreshDerivedState()
        state.surface = .sessionList

        let panel = try PanelHost(state, notchHeight: 32)
        defer { panel.close() }
        panel.settle()
        // PanelHost uses a 510pt window; a single compact session + quota footer
        // is ~180–220pt tall, so the backdrop gap underneath must be large.
        let gap = try panel.gapUnderPanel()
        XCTAssertGreaterThan(gap, 200, "single-session panel stretched to fill window (gap=\(gap)pt)")
    }

    func testSingleSessionQuotaDetailPanelExpandsVisibly() throws {
        let state = AppState()
        var kiroTotals = KiroUsageTotals()
        kiroTotals.credits = 12.5
        kiroTotals.turnCount = 3
        state.kiroUsage = KiroUsageScanner.Snapshot(
            last5h: kiroTotals,
            today: kiroTotals,
            hourlyCredits: [1, 2, 3],
            scannedAt: Date()
        )
        var s = SessionSnapshot(startTime: Date().addingTimeInterval(-240))
        s.source = "kiro"
        s.cwd = "/Users/dev/code/t3code"
        s.status = .running
        s.currentTool = "execute_bash"
        s.toolDescription = "npm test"
        state.sessions = ["s0": s]
        state.activeSessionId = "s0"
        state.refreshDerivedState()
        state.surface = .sessionList

        let panel = try PanelHost(state, notchHeight: 32)
        defer { panel.close() }
        panel.settle()
        let collapsedHeight = panel.height - (try panel.gapUnderPanel())

        state.showQuotaDetailPanel = true
        panel.settle()
        let expandedGap = try panel.gapUnderPanel()
        let expandedHeight = panel.height - expandedGap

        XCTAssertGreaterThan(expandedHeight - collapsedHeight, 50, "quota detail drawer did not expand visibly")
        XCTAssertGreaterThan(expandedGap, 0, "expanded quota detail drawer ran off the bottom of the window")
    }

    func testVisibleIslandHitGeometryExcludesTransparentSpacerBelowIsland() {
        let panelFrame = NSRect(x: 650, y: 460, width: 620, height: 620)
        // Island is 580x280 anchored at the top center with a 5pt floating-pill top inset:
        // x in [670, 1250], y in [795, 1075]
        XCTAssertTrue(PanelIslandHitGeometry.contains(
            pointer: NSPoint(x: 960, y: 810),
            panelFrame: panelFrame,
            islandWidth: 580,
            islandHeight: 280,
            topInset: 5
        ))
        // Transparent spacer directly underneath the visible island must not count as hovered.
        XCTAssertFalse(PanelIslandHitGeometry.contains(
            pointer: NSPoint(x: 960, y: 780),
            panelFrame: panelFrame,
            islandWidth: 580,
            islandHeight: 280,
            topInset: 5
        ))
        // Above the floating-pill 5pt top inset is also outside.
        XCTAssertFalse(PanelIslandHitGeometry.contains(
            pointer: NSPoint(x: 960, y: 1078),
            panelFrame: panelFrame,
            islandWidth: 580,
            islandHeight: 280,
            topInset: 5
        ))
    }

    func testFewTallSessionsStayInsideTheWindow() throws {
        // Four sessions — under the five the window is sized for — but with
        // a task list, an approval row and a recap they ran ~150pt past the
        // 510pt window, footer and all.
        let state = try tallSessions(count: 4)
        defer { state.release() }
        let panel = try PanelHost(state.state, notchHeight: 32)
        defer { panel.close() }
        panel.settle()
        XCTAssertGreaterThan(try panel.gapUnderPanel(), 0, "the session list runs off the bottom of the window")
    }

    func testTallSessionsAtALargeFontStayInsideTheWindow() throws {
        UserDefaults.standard.set(16, forKey: SettingsKey.contentFontSize)
        let state = try tallSessions(count: 4)
        defer { state.release() }
        let panel = try PanelHost(state.state, notchHeight: 37)
        defer { panel.close() }
        panel.settle()
        XCTAssertGreaterThan(try panel.gapUnderPanel(), 0, "the session list runs off the bottom of the window")
    }

    func testSqueezedBranchKeepsAFewCharacters() {
        // A long project name used to leave the branch an icon and "…".
        let short = BranchLabelMetrics.minimumWidth(for: "main", fontSize: 11)
        let long = BranchLabelMetrics.minimumWidth(for: "feature/very-long-branch-name-for-onboarding-flow", fontSize: 11)
        let twelve = BranchLabelMetrics.minimumWidth(for: String(repeating: "x", count: 12), fontSize: 11)
        XCTAssertLessThan(short, twelve, "a short branch must not be padded")
        XCTAssertEqual(long, twelve, accuracy: 1, "a long branch keeps room for twelve characters")
    }

    // MARK: - Question card

    func testQuestionWithManyOptionsKeepsItsButtonsInsideTheWindow() async throws {
        // Ten options with descriptions used to push option 10, "Other" and
        // the Dismiss / Skip row past the bottom of the 510pt window.
        let state = AppState()
        var s = SessionSnapshot()
        s.source = "claude"
        s.cwd = "/Users/dev/code/web-app"
        s.status = .waitingQuestion
        state.sessions = ["q": s]
        state.activeSessionId = "q"
        let regions = (1...10).map { ("region-\($0)", Optional("Latency to the team: medium")) }
        let release = try await DemoRequests.enqueueQuestion(state, sessionId: "q", cwd: "/Users/dev/code/web-app", items: [
            ("Which region should the staging stack deploy to?", "Region", regions, false),
        ])
        defer { release() }
        state.refreshDerivedState()
        state.surface = .questionCard(sessionId: "q")
        let panel = try PanelHost(state, notchHeight: 32)
        defer { panel.close() }
        panel.settle()
        XCTAssertGreaterThan(try panel.gapUnderPanel(), 0, "the question card runs off the bottom of the window")
    }

    // MARK: - Approval card

    func testApprovalCardHeadsItselfWithTheSessionAsking() async throws {
        // With several sessions queued, the card said only "! Bash" — not
        // which project's command it was about to allow. It now opens with
        // the same context row as a question card (agent icon + project),
        // which only a card whose session is gone goes without.
        func cardHeight(sessionKnown: Bool) async throws -> CGFloat {
            let state = AppState()
            var s = SessionSnapshot()
            s.source = "codex"
            s.cwd = "/Users/dev/code/api-server"
            s.status = .waitingApproval
            if sessionKnown { state.sessions = ["c": s] }
            state.activeSessionId = "c"
            let release = await DemoRequests.enqueuePermission(state, event: try DemoRequests.hookEvent([
                "hook_event_name": "PermissionRequest", "session_id": "c", "cwd": "/Users/dev/code/api-server",
                "_source": "codex", "tool_name": "Bash", "tool_input": ["command": "cargo test"],
            ]))
            defer { release() }
            state.refreshDerivedState()
            state.surface = .approvalCard(sessionId: "c")
            let panel = try PanelHost(state, notchHeight: 32)
            defer { panel.close() }
            panel.settle()
            return panel.height - (try panel.gapUnderPanel())
        }
        let withRow = try await cardHeight(sessionKnown: true)
        let withoutRow = try await cardHeight(sessionKnown: false)
        XCTAssertGreaterThan(withRow - withoutRow, 14, "the approval card has no session context row")
    }

    // MARK: - Fixtures

    private struct Demo {
        let state: AppState
        let release: () -> Void
    }

    private func tallSessions(count: Int) throws -> Demo {
        let state = AppState()
        var usage = ClaudeUsageTotals()
        usage.outputTokens = 96_000
        state.claudeUsage = ClaudeUsageScanner.Snapshot(last5h: usage, today: usage, hourlyOutputTokens: [1, 2, 3], scannedAt: Date())
        for index in 0..<count {
            var s = SessionSnapshot(startTime: Date().addingTimeInterval(-600))
            s.source = "claude"
            s.cwd = "/Users/dev/code/project-\(index)"
            s.gitBranch = "feat/branch-\(index)"
            s.status = .running
            s.currentTool = "Edit"
            s.toolDescription = "src/components/Dashboard.tsx"
            s.lastUserPrompt = "Add filters to the dashboard page"
            s.addRecentMessage(ChatMessage(isUser: true, text: "Add filters to the dashboard page"))
            s.addRecentMessage(ChatMessage(isUser: false, text: "Adding a date-range and status filter bar above the orders table."))
            s.agentTasks = AgentTaskList(items: (1...5).map {
                AgentTaskItem(id: "t\($0)", title: "Task \($0)", status: $0 < 3 ? .completed : ($0 == 3 ? .inProgress : .pending))
            })
            state.sessions["s\(index)"] = s
        }
        state.activeSessionId = "s0"
        state.refreshDerivedState()
        state.surface = .sessionList
        return Demo(state: state, release: {})
    }
}
