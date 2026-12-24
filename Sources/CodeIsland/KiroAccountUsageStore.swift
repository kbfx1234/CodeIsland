import Combine
import Foundation
import SQLite3
import CodeIslandCore

@MainActor
final class KiroAccountUsageStore: ObservableObject {
    static let shared = KiroAccountUsageStore(
        liveReader: { KiroAccountUsageClient.fetch() },
        profileReader: { activeProfileARN() },
        historyPath: SessionPersistence.dirPath + "/kiro-account-usage.json"
    )

    /// How often the live total is sampled while the app runs. The 5-hour and
    /// today figures are measured between samples, so they are only as fine
    /// as this.
    static let pollInterval: TimeInterval = 5 * 60

    typealias DataReader = @Sendable () -> Data?
    typealias LiveReader = @Sendable () -> KiroAccountUsageSnapshot?
    typealias ProfileReader = @Sendable () -> String?

    @Published private(set) var snapshot: KiroAccountUsageSnapshot?
    @Published private(set) var error: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isUsingCache = false
    @Published private(set) var lastAttempt: Date?
    /// Live totals read so far, kept across launches at `historyPath`.
    @Published private(set) var history: KiroAccountUsageHistory

    private let dataReader: DataReader
    private let liveReader: LiveReader
    private let profileReader: ProfileReader
    private let historyPath: String?
    private let historyWriter = DispatchQueue(label: "com.codeisland.kiro-usage-history", qos: .utility)
    private var refreshTask: Task<Void, Never>?
    private var pollTimer: Timer?

    nonisolated static func activeProfileARN(
        databasePath: String = NSHomeDirectory() + "/Library/Application Support/kiro-cli/data.sqlite3"
    ) -> String? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        defer { sqlite3_close_v2(db) }

        var statement: OpaquePointer?
        let sql = "SELECT value FROM state WHERE key = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = "api.codewhisperer.profile".withCString { pointer in
            sqlite3_bind_text(statement, 1, pointer, -1, transient)
        }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_text(statement, 0) else { return nil }
        let raw = String(cString: bytes)
        guard let data = raw.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return value["arn"] as? String
    }

    init(
        databasePathProvider: @escaping @Sendable () -> String = {
            NSHomeDirectory() + "/Library/Application Support/Kiro/User/globalStorage/state.vscdb"
        },
        dataReader: DataReader? = nil,
        liveReader: @escaping LiveReader = { nil },
        profileReader: @escaping ProfileReader = { nil },
        historyPath: String? = nil
    ) {
        self.liveReader = liveReader
        self.profileReader = profileReader
        self.historyPath = historyPath
        self.history = historyPath.flatMap(Self.loadHistory(path:)) ?? KiroAccountUsageHistory()
        if let dataReader {
            self.dataReader = dataReader
        } else {
            self.dataReader = { Self.readAgentJSON(path: databasePathProvider()) }
        }
    }

    deinit {
        pollTimer?.invalidate()
        refreshTask?.cancel()
    }

    /// Samples the live total now and every `pollInterval`, whether or not the
    /// panel is open: a window can only be measured from samples inside it.
    func startAutoRefresh() {
        guard pollTimer == nil else { return }
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard UserDefaults.standard.bool(forKey: SettingsKey.showUsageStats) else { return }
                self?.refresh()
            }
        }
        pollTimer?.tolerance = 30
    }

    func refreshOnExpansion(now: Date = Date()) {
        // Hovering back across the notch may open the list again right away.
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < 15 { return }
        refresh()
    }

    func refresh() {
        guard refreshTask == nil else { return }
        let reader = dataReader
        let liveReader = liveReader
        let profileReader = profileReader
        lastAttempt = Date()
        isLoading = true
        refreshTask = Task { [weak self] in
            let result: (KiroAccountUsageSnapshot?, String?, Bool, String?) = await Task.detached(priority: .utility) {
                if let live = liveReader() { return (live, nil, false, profileReader()) }
                guard let data = reader() else { return (nil, "Kiro account usage cache unavailable", false, nil) }
                guard let snapshot = KiroAccountUsageParser.parse(data: data) else {
                    return (nil, "Kiro account usage cache format not recognized", false, nil)
                }
                return (snapshot, nil, true, nil)
            }.value
            guard !Task.isCancelled, let self else { return }
            // Only a live reply is a sample of Kiro CLI's account: the IDE
            // cache is as old as the IDE's last fetch, and maybe another account.
            if let live = result.0, !result.2 {
                self.recordSample(live, profile: result.3 ?? "")
            }
            self.snapshot = result.0
            self.error = result.1
            self.isUsingCache = result.2
            self.isLoading = false
            self.refreshTask = nil
        }
    }

    private func recordSample(_ live: KiroAccountUsageSnapshot, profile: String) {
        var updated = history
        guard updated.record(profile: profile, usage: live.currentUsage, at: live.fetchedAt) else { return }
        history = updated
        guard let historyPath else { return }
        historyWriter.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(updated) else { return }
            PrivateFiles.prepareFolder((historyPath as NSString).deletingLastPathComponent)
            try? PrivateFiles.write(data, to: historyPath)
        }
    }

    private nonisolated static func loadHistory(path: String) -> KiroAccountUsageHistory? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(KiroAccountUsageHistory.self, from: data)
    }

    private nonisolated static func readAgentJSON(path: String) -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        defer { sqlite3_close_v2(db) }

        var statement: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = "kiro.kiroAgent".withCString { pointer in
            sqlite3_bind_text(statement, 1, pointer, -1, transient)
        }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        let length = Int(sqlite3_column_bytes(statement, 0))
        return Data(bytes: bytes, count: length)
    }
}
