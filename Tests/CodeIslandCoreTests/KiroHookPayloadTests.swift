import XCTest
@testable import CodeIslandCore

/// Kiro CLI: an event its V3 harness delivers twice (CodeIsland's hook in
/// ~/.kiro/hooks, and the codeisland agent's) carries the stdin's digest.
final class KiroHookPayloadTests: XCTestCase {
    private func intake(_ stdin: [String: Any], source: String? = "kiro", digest: String = "digest-1") throws -> HookIntake {
        try XCTUnwrap(HookIntake(stdin: stdin, facts: HookIntake.Facts(sourceTag: source, stdinDigest: { digest })))
    }

    func testAV3EventCarriesItsStdinsDigest() throws {
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "SessionEnd"] {
            let payload = try intake([
                "hook_event_name": event, "session_id": "sess_5e748cf0", "cwd": "/Users/u/project",
            ]).payload
            XCTAssertEqual(payload[CursorHookPayload.digestKey] as? String, "digest-1", event)
        }
    }

    /// V2 runs the agent's hooks alone, so nothing of it comes twice.
    func testAV2EventCarriesNone() throws {
        for event in ["agentSpawn", "userPromptSubmit", "preToolUse", "postToolUse", "stop"] {
            let payload = try intake([
                "hook_event_name": event, "session_id": "4c1f0a52-0000-4000-8000-000000000001", "cwd": "/Users/u/project",
            ]).payload
            XCTAssertNil(payload[CursorHookPayload.digestKey], event)
        }
    }

    func testOtherAgentsEventsCarryNone() throws {
        let payload = try intake(["hook_event_name": "Stop", "session_id": "s1"], source: "claude").payload
        XCTAssertNil(payload[CursorHookPayload.digestKey])
        XCTAssertFalse(KiroHookPayload.mayArriveTwice(source: nil, payload: ["hook_event_name": "Stop"]))
        XCTAssertTrue(KiroHookPayload.mayArriveTwice(source: "kiro-cli", payload: ["hook_event_name": "Stop"]))
    }

    /// Both copies come within moments; the next turn's Stop, which reads
    /// the same, a while later.
    func testOnlyACopyArrivingAtOnceIsARepeat() {
        var filter = CursorHookDeliveryFilter(window: KiroHookPayload.repeatWindow)
        let start = Date()
        XCTAssertFalse(filter.isRepeat(digest: "stop", now: start))
        XCTAssertTrue(filter.isRepeat(digest: "stop", now: start.addingTimeInterval(0.3)))
        XCTAssertFalse(filter.isRepeat(digest: "stop", now: start.addingTimeInterval(2)))
    }

    func testAPermissionRequestLeavesTheDecisionWithKiro() throws {
        let request = try intake([
            "hook_event_name": "PermissionRequest",
            "session_id": "sess_5e748cf0",
            "cwd": "/Users/u/project",
            "tool_name": "read_file",
            "tool_input": ["path": "/Users/u/notes/todo.md"],
            "permission": ["capability": "fs_read", "paths": ["/Users/u/notes/todo.md"]],
        ])
        XCTAssertTrue(request.isPermission)
        XCTAssertFalse(request.waitsForAnswer)
        XCTAssertNil(request.stdout(forAnswer: Data("{}".utf8)))
        let allow = Data(#"{"hookSpecificOutput":{"decision":{"behavior":"allow"}}}"#.utf8)
        XCTAssertNil(request.stdout(forAnswer: allow))
        XCTAssertTrue(KiroHookPayload.isPermissionRequest(source: "kiro-cli", eventName: "permissionRequest"))
    }

    /// Everyone else still gets the island's answer as it is.
    func testOtherAgentsAnswersAreUnchanged() throws {
        let request = try intake(
            ["hook_event_name": "PermissionRequest", "session_id": "cb-1", "tool_name": "Bash"],
            source: "codebuddy"
        )
        XCTAssertEqual(request.answerFormat, .verbatim)
        let allow = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8)
        XCTAssertEqual(request.stdout(forAnswer: allow), allow)
    }
}
