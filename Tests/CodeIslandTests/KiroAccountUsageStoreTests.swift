import XCTest
@testable import CodeIsland
import CodeIslandCore
import SQLite3

@MainActor
final class KiroAccountUsageStoreTests: XCTestCase {
    private func makeDatabase(with value: String) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("kiro-state-\(UUID().uuidString).vscdb").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT UNIQUE, value BLOB);", nil, nil, nil), SQLITE_OK)
        let sql = "INSERT INTO ItemTable(key, value) VALUES(?, ?);"
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { if let statement { sqlite3_finalize(statement) } }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = "kiro.kiroAgent".withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
        _ = value.withCString { sqlite3_bind_text(statement, 2, $0, -1, transient) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        return path
    }

    func testRefreshParsesInjectedReadOnlyCache() async throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "kiro.resourceNotifications.usageState": [
                "usageBreakdowns": [[
                    "type": "CREDIT",
                    "currentUsage": 5316.10,
                    "usageLimit": 5000,
                    "resetDate": "2026-10-01T00:00:00Z",
                ]],
                "timestamp": 1_789_551_790_802,
            ],
        ])
        let store = KiroAccountUsageStore(dataReader: { data })
        store.refresh()
        for _ in 0..<20 {
            if store.snapshot != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.snapshot)
        XCTAssertEqual(store.snapshot?.currentUsage ?? 0, 5316.10, accuracy: 0.0001)
        XCTAssertEqual(store.snapshot?.usageLimit ?? 0, 5000, accuracy: 0.0001)
        XCTAssertTrue(store.isUsingCache)
        XCTAssertNil(store.error)
    }

    func testExpansionUsesACPBeforeCacheAndSkipsImmediateReopening() async throws {
        let live = KiroAccountUsageSnapshot(
            currentUsage: 1, usageLimit: 100, percentageUsed: 1, currentOverages: 0,
            resetAt: nil, fetchedAt: Date()
        )
        let store = KiroAccountUsageStore(dataReader: {
            XCTFail("A successful ACP reply should bypass the cache")
            return nil
        }, liveReader: { live })
        store.refreshOnExpansion()
        await waitUntil("ACP snapshot") { store.snapshot == live }
        XCTAssertFalse(store.isUsingCache)
        let started = try XCTUnwrap(store.lastAttempt)
        store.refreshOnExpansion(now: started.addingTimeInterval(1))
        XCTAssertEqual(store.lastAttempt, started)
        XCTAssertFalse(store.isLoading)
    }

    func testRefreshDoesNotKeepStaleSnapshotWhenCacheIsUnavailable() async throws {
        let store = KiroAccountUsageStore(dataReader: { nil })
        store.refresh()
        for _ in 0..<20 {
            if !store.isLoading { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.error, "Kiro account usage cache unavailable")
    }

    func testRefreshReadsTheKiroStateDatabaseReadOnly() async throws {
        let value = #"{"kiro.resourceNotifications.usageState":{"usageBreakdowns":[{"type":"CREDIT","currentUsage":5415.95,"usageLimit":5000,"resetDate":"2026-10-01T00:00:00Z"}]}}"#
        let path = try makeDatabase(with: value)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = KiroAccountUsageStore(databasePathProvider: { path })
        store.refresh()
        for _ in 0..<20 {
            if store.snapshot != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.snapshot?.currentUsage ?? 0, 5415.95, accuracy: 0.0001)
        XCTAssertNil(store.error)
    }

    func testLiveReadsAreKeptAsSamplesAcrossLaunchesButCacheReadsAreNot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("kiro-account-usage.json").path
        let live = KiroAccountUsageSnapshot(
            currentUsage: 3941.10, usageLimit: 2000, percentageUsed: 197, currentOverages: 1941.10,
            resetAt: nil, fetchedAt: Date()
        )
        let store = KiroAccountUsageStore(
            dataReader: { nil }, liveReader: { live }, profileReader: { "arn:profile/shared" }, historyPath: path
        )
        store.refresh()
        await waitUntil("live snapshot") { store.snapshot == live }
        XCTAssertEqual(store.history.samples(for: "arn:profile/shared").map(\.usage), [3941.10])

        await waitUntil("history written") { FileManager.default.fileExists(atPath: path) }
        let reopened = KiroAccountUsageStore(historyPath: path)
        XCTAssertEqual(reopened.history.samples(for: "arn:profile/shared").map(\.usage), [3941.10])

        let cacheData = try JSONSerialization.data(withJSONObject: [
            "kiro.resourceNotifications.usageState": [
                "usageBreakdowns": [["type": "CREDIT", "currentUsage": 10, "usageLimit": 50,
                                     "resetDate": "2026-10-01T00:00:00Z"]],
            ],
        ])
        let cached = KiroAccountUsageStore(dataReader: { cacheData }, profileReader: { "arn:profile/shared" })
        cached.refresh()
        await waitUntil("cache snapshot") { cached.snapshot != nil }
        XCTAssertTrue(cached.history.samples.isEmpty)
    }
}
