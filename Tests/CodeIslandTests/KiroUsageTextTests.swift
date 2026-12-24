import XCTest
@testable import CodeIsland
@testable import CodeIslandCore

@MainActor
final class KiroUsageTextTests: XCTestCase {
    private func build(_ usage: KiroUsageScanner.Snapshot) -> UnifiedQuotaProvider? {
        let account = KiroAccountUsageSnapshot(
            currentUsage: 3941.10, usageLimit: 2000, percentageUsed: 197, currentOverages: 1941.10,
            resetAt: nil, fetchedAt: Date()
        )
        return UnifiedQuotaBuilder.build(
            claudeSnapshot: nil, claudeError: nil, claudeUsage: nil,
            showClaudeQuota: false, showUsageStats: true,
            codexSnapshot: nil, codexPlanType: nil, codexLocalUsage: nil, codexError: nil,
            kiroAccount: account, kiroIsUsingCache: false, kiroUsage: usage,
            l10n: L10n.shared
        ).first { $0.id == "kiro" }
    }

    func testAccountWindowsStayBesideTheQuotaBeforeTheyAreMeasured() throws {
        let usage = KiroUsageScanner.Snapshot(
            last5h: KiroUsageTotals(), today: KiroUsageTotals(), hourlyCredits: [], scannedAt: Date(),
            source: .accountTotal, last5hCoverage: .pending, todayCoverage: .pending
        )
        let provider = try XCTUnwrap(build(usage))
        let summary = try XCTUnwrap(provider.localSummary)
        XCTAssertEqual(summary.components(separatedBy: "—").count - 1, 2)
        XCTAssertNotNil(provider.localSummaryHelp)
    }

    func testPartialAccountWindowReadsAsALowerBound() throws {
        var today = KiroUsageTotals()
        today.add(credits: 8.9)
        let usage = KiroUsageScanner.Snapshot(
            last5h: today, today: today, hourlyCredits: [], scannedAt: Date(),
            source: .accountTotal, last5hCoverage: .complete, todayCoverage: .partial
        )
        let provider = try XCTUnwrap(build(usage))
        let summary = try XCTUnwrap(provider.localSummary)
        XCTAssertTrue(summary.contains("≥8.9"), summary)
        XCTAssertEqual(summary.components(separatedBy: "≥").count - 1, 1)
    }

    func testLocalRecordsKeepTheirPlainFiguresAndNoHint() throws {
        var totals = KiroUsageTotals()
        totals.add(credits: 2.5)
        let usage = KiroUsageScanner.Snapshot(
            last5h: totals, today: totals, hourlyCredits: [], scannedAt: Date()
        )
        let provider = try XCTUnwrap(build(usage))
        XCTAssertFalse(provider.localSummary?.contains("≥") ?? true)
        XCTAssertNil(provider.localSummaryHelp)
    }
}
