import XCTest
@testable import CodeIslandCore

final class KiroUsageScannerTests: XCTestCase {
    private func cliData(id: String, at date: Date, credits: Double) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try JSONSerialization.data(withJSONObject: [
            "session_id": id,
            "session_state": ["conversation_metadata": ["user_turn_metadatas": [[
                "end_timestamp": formatter.string(from: date),
                "metering_usage": [
                    ["unit": "credit", "value": credits],
                    ["unit": "tokens", "value": 999],
                ],
            ]]]],
        ])
    }

    private func line(id: String, at date: Date, usage: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: date)
        return "{\"id\":\"\(id)\",\"timestamp\":\"\(timestamp)\",\"payload\":{\"type\":\"usage_summary\",\"promptTurnSummaries\":[{\"unit\":\"credit\",\"usage\":\(usage)}]}}"
    }

    func testParseUsageSummaryExtractsOnlyCreditUnits() {
        let now = Date()
        let parsed = KiroUsageScanner.parseUsageSummary(line(id: "u1", at: now, usage: 2.5))
        XCTAssertEqual(parsed?.id, "u1")
        XCTAssertEqual(parsed?.credits, 2.5)
    }

    func testScanAggregatesRecentAndTodayCredits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let messages = root.appendingPathComponent("sessions/a/messages.jsonl")
        try FileManager.default.createDirectory(at: messages.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let content = [
            line(id: "recent", at: now.addingTimeInterval(-3600), usage: 1.25),
            line(id: "morning", at: now.addingTimeInterval(-8 * 3600), usage: 3.5),
            line(id: "old", at: now.addingTimeInterval(-30 * 3600), usage: 99),
        ].joined(separator: "\n")
        try content.write(to: messages, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now)
        XCTAssertEqual(snapshot.last5h.credits, 1.25, accuracy: 0.0001)
        XCTAssertEqual(snapshot.today.credits, 4.75, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5h.turnCount, 1)
        XCTAssertEqual(snapshot.today.turnCount, 2)
        XCTAssertEqual(snapshot.scannedFiles, 1)
        XCTAssertNil(snapshot.notice)
    }

    func testIncrementalCacheKeepsExistingRowsAndDeduplicatesAppends() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let messages = root.appendingPathComponent("sessions/a/messages.jsonl")
        try FileManager.default.createDirectory(at: messages.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let first = line(id: "first", at: now.addingTimeInterval(-60), usage: 1.0)
        let duplicate = line(id: "first", at: now.addingTimeInterval(-30), usage: 9.0)
        let second = line(id: "second", at: now.addingTimeInterval(-10), usage: 2.0)
        try first.write(to: messages, atomically: true, encoding: .utf8)

        var cache = KiroUsageScanner.FileCache()
        let initial = KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache)
        XCTAssertEqual(initial.today.credits, 1.0, accuracy: 0.0001)

        let handle = try FileHandle(forWritingTo: messages)
        handle.seekToEndOfFile()
        handle.write(Data(("\n" + duplicate + "\n" + second).utf8))
        try handle.close()

        let updated = KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache)
        XCTAssertEqual(updated.today.credits, 3.0, accuracy: 0.0001)
        XCTAssertEqual(updated.today.turnCount, 2)
    }

    func testDuplicateUsageIDAcrossSessionFilesCountsOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("sessions/a/messages.jsonl")
        let second = root.appendingPathComponent("sessions/b/messages.jsonl")
        try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try line(id: "shared", at: now.addingTimeInterval(-30), usage: 4)
            .write(to: first, atomically: true, encoding: .utf8)
        try line(id: "shared", at: now.addingTimeInterval(-20), usage: 4)
            .write(to: second, atomically: true, encoding: .utf8)

        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now)
        XCTAssertEqual(snapshot.today.credits, 4, accuracy: 0.0001)
        XCTAssertEqual(snapshot.today.turnCount, 1)
    }

    func testFormatCreditsIsCompact() {
        XCTAssertEqual(KiroUsageScanner.formatCredits(2.5), "2.5")
        XCTAssertEqual(KiroUsageScanner.formatCredits(1000), "1K")
    }

    func testCLIAndIDEUsageAreCombinedWithoutCountingTranscriptText() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("sessions/cli/a.json")
        let ide = root.appendingPathComponent("sessions/ide/messages.jsonl")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ide.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try cliData(id: "cli-session", at: now.addingTimeInterval(-10), credits: 10.09).write(to: cli)
        try line(id: "ide-usage", at: now.addingTimeInterval(-10), usage: 0.49)
            .write(to: ide, atomically: true, encoding: .utf8)
        try line(id: "transcript-duplicate", at: now.addingTimeInterval(-10), usage: 99)
            .write(to: cli.deletingPathExtension().appendingPathExtension("jsonl"), atomically: true, encoding: .utf8)
        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now)
        XCTAssertEqual(snapshot.last5h.credits, 10.58, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5h.turnCount, 2)
        XCTAssertEqual(snapshot.scannedCLIFiles, 1)
        XCTAssertEqual(snapshot.scannedFiles, 2)
    }

    func testEmptyKiroHomeReportsAUsefulNotice() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: Date())
        XCTAssertEqual(snapshot.scannedFiles, 0)
        XCTAssertEqual(snapshot.notice, "No Kiro local usage records yet")
    }

    func testCLICopiedSessionMetadataCountsOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("sessions/cli/a.json")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let data = try cliData(id: "shared-session", at: now.addingTimeInterval(-10), credits: 10.09)
        try data.write(to: cli)
        try data.write(to: cli.deletingLastPathComponent().appendingPathComponent("copy.json"))
        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now)
        XCTAssertEqual(snapshot.last5h.credits, 10.09, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5h.turnCount, 1)
    }

    func testCLISameSizeRewriteReplacesCachedUsage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("sessions/cli/a.json")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let first = try cliData(id: "session", at: now.addingTimeInterval(-10), credits: 1)
        let second = try cliData(id: "session", at: now.addingTimeInterval(-10), credits: 2)
        XCTAssertEqual(first.count, second.count)
        try first.write(to: cli)
        var cache = KiroUsageScanner.FileCache()
        XCTAssertEqual(KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache).last5h.credits, 1)
        try second.write(to: cli)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(1)], ofItemAtPath: cli.path)
        XCTAssertEqual(KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache).last5h.credits, 2)
    }

    func testMalformedCLIRecordReportsUnreadableWithoutChangingIDEUsage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("sessions/cli/a.json")
        let ide = root.appendingPathComponent("sessions/ide/messages.jsonl")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ide.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try "{partial".write(to: cli, atomically: true, encoding: .utf8)
        try line(id: "ide", at: now.addingTimeInterval(-10), usage: 0.49)
            .write(to: ide, atomically: true, encoding: .utf8)
        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now)
        XCTAssertEqual(snapshot.last5h.credits, 0.49, accuracy: 0.0001)
        XCTAssertEqual(snapshot.unreadableFiles, 1)
        XCTAssertEqual(snapshot.scannedCLIFiles, 0)
    }

    func testCLIBrokenRewriteDoesNotRetainOldCredits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("sessions/cli/a.json")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try cliData(id: "session", at: now.addingTimeInterval(-10), credits: 10).write(to: cli)
        var cache = KiroUsageScanner.FileCache()
        XCTAssertEqual(KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache).last5h.credits, 10)
        try "{partial".write(to: cli, atomically: true, encoding: .utf8)
        let broken = KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache)
        XCTAssertEqual(broken.last5h.credits, 0)
        XCTAssertEqual(broken.unreadableFiles, 1)
        try cliData(id: "session", at: now.addingTimeInterval(-10), credits: 12).write(to: cli)
        XCTAssertEqual(KiroUsageScanner.scan(kiroHome: root.path, now: now, cache: &cache).last5h.credits, 12)
    }

    private func sample(_ profile: String, _ time: Date, _ usage: Double) -> KiroAccountUsageHistory.Sample {
        KiroAccountUsageHistory.Sample(profile: profile, timestamp: time, usage: usage)
    }

    private func today(_ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
    }

    func testAccountSamplesReplaceLocalRecordsAndSplitShortSpansAtWindowStart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let messages = root.appendingPathComponent("sessions/a/messages.jsonl")
        try FileManager.default.createDirectory(at: messages.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = today(17)
        try line(id: "mine", at: now.addingTimeInterval(-600), usage: 1).write(to: messages, atomically: true, encoding: .utf8)

        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now, accountProfile: "active", accountSamples: [
            sample("active", today(11, 55), 100),
            // 10 minutes across the 5-hour window's start: half counts.
            sample("active", today(12, 5), 110),
            sample("active", today(14), 150),
            sample("active", today(16, 58), 200),
            sample("other", today(13), 9000),
            sample("other", today(16, 59), 9500),
        ])

        XCTAssertEqual(snapshot.source, .accountTotal)
        XCTAssertEqual(snapshot.last5h.credits, 95, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5hCoverage, .complete)
        // Nothing was sampled between midnight and 11:55.
        XCTAssertEqual(snapshot.today.credits, 100, accuracy: 0.0001)
        XCTAssertEqual(snapshot.todayCoverage, .partial)
        XCTAssertEqual(KiroUsageScanner.formatWindow(snapshot.last5h, coverage: snapshot.last5hCoverage), "95")
        XCTAssertEqual(KiroUsageScanner.formatWindow(snapshot.today, coverage: snapshot.todayCoverage), "≥100")
    }

    func testLongGapAcrossWindowStartIsNotAttributedToTheWindow() throws {
        // Yesterday's last sample, then sampling resumed this morning: when in
        // the gap the 496 credits were used is unknown.
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today(16, 41))!
        let now = today(11, 47)
        let snapshot = try XCTUnwrap(KiroUsageScanner.accountSnapshot(points: [
            (yesterday, 3444.95),
            (today(11, 40), 3941.10),
            (today(11, 45), 3950.00),
        ], now: now))

        XCTAssertEqual(snapshot.today.credits, 8.9, accuracy: 0.0001)
        XCTAssertEqual(snapshot.todayCoverage, .partial)
        XCTAssertEqual(snapshot.last5h.credits, 8.9, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5hCoverage, .partial)
        XCTAssertTrue(snapshot.hasDisplayableUsage)
    }

    func testFirstSampleShowsPendingWindowsInsteadOfDisappearing() throws {
        let now = today(11, 47)
        let snapshot = try XCTUnwrap(KiroUsageScanner.accountSnapshot(points: [
            (now.addingTimeInterval(-60), 3941.10),
        ], now: now))

        XCTAssertEqual(snapshot.last5hCoverage, .pending)
        XCTAssertEqual(snapshot.todayCoverage, .pending)
        XCTAssertTrue(snapshot.last5h.isEmpty && snapshot.today.isEmpty)
        XCTAssertTrue(snapshot.hasDisplayableUsage)
        XCTAssertEqual(KiroUsageScanner.formatWindow(snapshot.today, coverage: snapshot.todayCoverage), "—")
    }

    func testAccountTotalNotSampledRecentlyFallsBackToLocalRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let messages = root.appendingPathComponent("sessions/a/messages.jsonl")
        try FileManager.default.createDirectory(at: messages.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = today(17)
        try line(id: "mine", at: now.addingTimeInterval(-600), usage: 1.5).write(to: messages, atomically: true, encoding: .utf8)

        let snapshot = KiroUsageScanner.scan(kiroHome: root.path, now: now, accountProfile: "active", accountSamples: [
            sample("active", today(13), 100),
            sample("active", today(14), 150),
        ])

        XCTAssertEqual(snapshot.source, .localRecords)
        XCTAssertEqual(snapshot.last5h.credits, 1.5, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5hCoverage, .complete)
    }

    func testFallInTotalIsNotCountedAndLeavesALowerBound() throws {
        let now = today(17)
        let snapshot = try XCTUnwrap(KiroUsageScanner.accountSnapshot(points: [
            (today(11, 58), 3895),
            (today(12, 3), 3900),
            (today(14), 3990),
            // A new billing cycle started.
            (today(15), 20),
            (today(16, 58), 50),
        ], now: now))

        XCTAssertEqual(snapshot.last5h.credits, 123, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5hCoverage, .partial)
    }

    func testRoundedLiveTotalAfterPreciseLogTotalIsNotAFall() throws {
        let now = today(17)
        let snapshot = try XCTUnwrap(KiroUsageScanner.accountSnapshot(points: [
            (today(11, 58), 3444.9512),
            (today(12, 3), 3444.95),
            (today(16, 58), 3460),
        ], now: now))

        XCTAssertEqual(snapshot.last5h.credits, 15.05, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5hCoverage, .complete)
    }

    func testStaleLastSampleLeavesALowerBound() throws {
        let now = today(17)
        let snapshot = try XCTUnwrap(KiroUsageScanner.accountSnapshot(points: [
            (today(11, 58), 100),
            (today(12, 3), 101),
            (today(16, 40), 150),
        ], now: now))

        XCTAssertEqual(snapshot.last5hCoverage, .partial)
    }

    func testIDELogSamplesJoinHistoryForTheActiveProfileOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        func row(_ time: Date, profile: String, usage: Double) -> String {
            "\(formatter.string(from: time)) [info] " + "{\"commandName\":\"GetUsageLimitsCommand\",\"input\":{\"profileArn\":\"\(profile)\"},\"output\":{\"usageBreakdownList\":[{\"resourceType\":\"CREDIT\",\"currentUsageWithPrecision\":\(usage)}],\"userInfo\":{\"userId\":\"u\"}}}"
        }
        let now = today(17)
        let log = root.appendingPathComponent("20261223T000000/window1/exthost/kiro.kiroAgent/q-client.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try [
            row(today(12, 30), profile: "active", usage: 120),
            row(today(12, 40), profile: "other", usage: 9000),
        ].joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        // Last written two days ago: cannot reach today's windows.
        let old = root.appendingPathComponent("20261221T000000/window1/exthost/kiro.kiroAgent/q-client.log")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try row(today(12, 35), profile: "active", usage: 1).write(to: old, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-48 * 3600)], ofItemAtPath: old.path
        )

        let snapshot = KiroUsageScanner.scan(
            kiroHome: root.appendingPathComponent("missing").path,
            now: now,
            accountLogsRoot: root.path,
            accountProfile: "active",
            accountSamples: [sample("active", today(12, 20), 100), sample("active", today(16, 58), 150)]
        )

        XCTAssertEqual(snapshot.source, .accountTotal)
        XCTAssertEqual(snapshot.last5h.credits, 50, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last5h.turnCount, 2)
    }

    func testHistoryKeepsProfilesApartAndDropsCloseAndExpiredSamples() throws {
        let now = today(17)
        var history = KiroAccountUsageHistory()
        XCTAssertTrue(history.record(profile: "a", usage: 1, at: now.addingTimeInterval(-49 * 3600)))
        XCTAssertTrue(history.record(profile: "a", usage: 10, at: now.addingTimeInterval(-120)))
        XCTAssertTrue(history.record(profile: "b", usage: 99, at: now.addingTimeInterval(-100)))
        XCTAssertFalse(history.record(profile: "a", usage: 11, at: now.addingTimeInterval(-90)))
        XCTAssertFalse(history.record(profile: "a", usage: .nan, at: now))
        XCTAssertTrue(history.record(profile: "a", usage: 12, at: now))

        XCTAssertEqual(history.samples(for: "a").map(\.usage), [10, 12])
        XCTAssertEqual(history.samples(for: "b").map(\.usage), [99])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(KiroAccountUsageHistory.self, from: encoder.encode(history))
        XCTAssertEqual(decoded.samples.map(\.usage), history.samples.map(\.usage))
    }
}
