import Foundation

public struct KiroUsageTotals: Equatable, Sendable {
    public var credits: Double = 0
    public var turnCount: Int = 0
    public var isEmpty: Bool { turnCount == 0 }

    public init() {}

    mutating func add(credits: Double) {
        self.credits += credits
        turnCount += 1
    }
}

/// Kiro credits used in the last 5 hours and today. When the active account's
/// billing total has been sampled recently, the windows are that total's
/// growth: every device and person on the account counts, as in the account
/// quota beside them. Otherwise they are the per-turn credits in this Mac's
/// Kiro session records.
public enum KiroUsageScanner {
    public static let sparklineHours = 12
    /// Longest span between two account samples whose growth is split across a
    /// window's start in proportion to time. Samples are taken every 5 minutes;
    /// a longer span (the Mac asleep, the app quit) is not split, because when
    /// in it the credits were used is unknown.
    public static let maximumSplitSpan: TimeInterval = 15 * 60
    /// The account total counts as being sampled while its newest sample is at
    /// most this old (a few missed 5-minute samples).
    public static let accountSampleFreshness: TimeInterval = 30 * 60
    /// The live total has two decimals and the IDE log's more, so the same
    /// total can read a little lower in the next sample.
    static let roundingTolerance = 0.05

    public enum Source: Equatable, Sendable {
        /// Per-turn credits in this Mac's Kiro session records.
        case localRecords
        /// Growth of the active account's billing total.
        case accountTotal
    }

    public enum Coverage: Equatable, Sendable {
        case complete
        /// Part of the window was not sampled, so the figure is a lower bound.
        case partial
        /// No span of the window has been measured yet.
        case pending
    }

    fileprivate struct CachedUsage: Sendable {
        let id: String
        let timestamp: Date
        let credits: Double
    }

    public struct Snapshot: Equatable, Sendable {
        public let last5h: KiroUsageTotals
        public let today: KiroUsageTotals
        public let hourlyCredits: [Double]
        public let scannedAt: Date
        public let scannedFiles: Int
        public let unreadableFiles: Int
        public let scannedCLIFiles: Int
        public let source: Source
        public let last5hCoverage: Coverage
        public let todayCoverage: Coverage

        public init(
            last5h: KiroUsageTotals,
            today: KiroUsageTotals,
            hourlyCredits: [Double],
            scannedAt: Date,
            scannedFiles: Int = 0,
            unreadableFiles: Int = 0,
            scannedCLIFiles: Int = 0,
            source: Source = .localRecords,
            last5hCoverage: Coverage = .complete,
            todayCoverage: Coverage = .complete
        ) {
            self.last5h = last5h
            self.today = today
            self.hourlyCredits = hourlyCredits
            self.scannedAt = scannedAt
            self.scannedFiles = scannedFiles
            self.unreadableFiles = unreadableFiles
            self.scannedCLIFiles = scannedCLIFiles
            self.source = source
            self.last5hCoverage = last5hCoverage
            self.todayCoverage = todayCoverage
        }

        /// Account windows show even before anything is measured ("—"), so
        /// the row does not vanish while the first samples come in.
        public var hasDisplayableUsage: Bool {
            source == .accountTotal || !(last5h.isEmpty && today.isEmpty)
        }

        /// What the footer shows; a rescan that changes none of it is dropped.
        public func showsSameFigures(as other: Snapshot?) -> Bool {
            guard let other else { return false }
            return last5h == other.last5h && today == other.today && source == other.source
                && last5hCoverage == other.last5hCoverage && todayCoverage == other.todayCoverage
        }

        public var notice: String? {
            if unreadableFiles > 0 { return "Some Kiro local records could not be read" }
            if scannedFiles == 0 { return "No Kiro local usage records yet" }
            if last5h.isEmpty && today.isEmpty { return "No Kiro usage in the selected period" }
            return nil
        }
    }

    public struct FileCache: Sendable {
        fileprivate struct FileEntry: Sendable {
            var consumedBytes: UInt64 = 0
            var events: [CachedUsage] = []
            var seenIDs: Set<String> = []
            var modificationDate: Date?
        }

        fileprivate var files: [String: FileEntry] = [:]

        public init() {}
    }

    public static func scan(
        kiroHome: String = NSHomeDirectory() + "/.kiro",
        now: Date = Date(),
        accountLogsRoot: String? = nil,
        accountProfile: String? = nil,
        accountSamples: [KiroAccountUsageHistory.Sample] = []
    ) -> Snapshot {
        var cache = FileCache()
        return scan(
            kiroHome: kiroHome,
            now: now,
            cache: &cache,
            accountLogsRoot: accountLogsRoot,
            accountProfile: accountProfile,
            accountSamples: accountSamples
        )
    }

    public static func scan(
        kiroHome: String = NSHomeDirectory() + "/.kiro",
        now: Date = Date(),
        cache: inout FileCache,
        accountLogsRoot: String? = nil,
        accountProfile: String? = nil,
        accountSamples: [KiroAccountUsageHistory.Sample] = []
    ) -> Snapshot {
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        let midnight = Calendar.current.startOfDay(for: now)
        let sparklineStart = now.addingTimeInterval(-Double(sparklineHours) * 3600)
        let cutoff = min(fiveHoursAgo, midnight, sparklineStart)
        var last5h = KiroUsageTotals()
        var today = KiroUsageTotals()
        var hourly = [Double](repeating: 0, count: sparklineHours)
        var activePaths = Set<String>()
        var globallySeenIDs = Set<String>()
        var scannedFiles = 0
        var unreadableFiles = 0
        var scannedCLIFiles = 0

        let sessions = URL(fileURLWithPath: kiroHome).appendingPathComponent("sessions")
        let cliSessions = sessions.appendingPathComponent("cli").standardizedFileURL
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let files = FileManager.default.enumerator(
            at: sessions, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        while let url = files?.nextObject() as? URL {
            let isCLI = url.pathExtension == "json"
                && url.deletingLastPathComponent().standardizedFileURL == cliSessions
            guard url.lastPathComponent == "messages.jsonl" || isCLI,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  (values.contentModificationDate ?? .distantPast) >= cutoff,
                  let size = values.fileSize else { continue }
            let path = url.path
            activePaths.insert(path)
            var entry = cache.files[path] ?? FileCache.FileEntry()
            let byteSize = UInt64(size)
            if isCLI {
                if byteSize != entry.consumedBytes || entry.modificationDate != values.contentModificationDate {
                    guard let data = try? Data(contentsOf: url), let events = parseCLIUsage(data) else {
                        entry.events.removeAll()
                        entry.seenIDs.removeAll()
                        entry.consumedBytes = byteSize
                        entry.modificationDate = values.contentModificationDate
                        cache.files[path] = entry
                        unreadableFiles += 1
                        continue
                    }
                    entry.events = events
                    entry.consumedBytes = byteSize
                    entry.modificationDate = values.contentModificationDate
                }
                scannedFiles += 1
                scannedCLIFiles += 1
            } else {
                if byteSize < entry.consumedBytes { entry = FileCache.FileEntry() }
                if byteSize > entry.consumedBytes, !consumeNewLines(path: path, into: &entry) {
                    unreadableFiles += 1
                } else {
                    scannedFiles += 1
                }
            }
            entry.events.removeAll { $0.timestamp < cutoff }
            cache.files[path] = entry

            for item in entry.events where item.timestamp <= now {
                guard globallySeenIDs.insert(item.id).inserted else { continue }
                if item.timestamp >= fiveHoursAgo { last5h.add(credits: item.credits) }
                if item.timestamp >= midnight { today.add(credits: item.credits) }
                let hoursAgo = Int(now.timeIntervalSince(item.timestamp) / 3600)
                if hoursAgo >= 0, hoursAgo < sparklineHours {
                    hourly[sparklineHours - 1 - hoursAgo] += item.credits
                }
            }
        }
        cache.files = cache.files.filter { activePaths.contains($0.key) }
        let localSnapshot = Snapshot(
            last5h: last5h,
            today: today,
            hourlyCredits: hourly,
            scannedAt: now,
            scannedFiles: scannedFiles,
            unreadableFiles: unreadableFiles,
            scannedCLIFiles: scannedCLIFiles
        )
        // Kiro IDE's log has samples only for the profile it is signed in to,
        // and only while it runs; without Kiro CLI's profile there is no way
        // to tell whose they are.
        var points = accountSamples
            .filter { $0.profile == (accountProfile ?? "") }
            .map { (timestamp: $0.timestamp, usage: $0.usage) }
        if let accountLogsRoot, let accountProfile {
            points += accountLogSamples(
                root: accountLogsRoot,
                profile: accountProfile,
                since: cutoff.addingTimeInterval(-maximumSplitSpan),
                now: now
            )
        }
        return accountSnapshot(points: points, now: now) ?? localSnapshot
    }

    /// The windows as growth of the account's billing total between samples.
    /// Nil when the total is not being sampled (no sample in the last
    /// `accountSampleFreshness`), so the local records are shown instead.
    static func accountSnapshot(
        points unsorted: [(timestamp: Date, usage: Double)],
        now: Date
    ) -> Snapshot? {
        let points = unsorted
            .filter { $0.timestamp <= now && $0.usage.isFinite && $0.usage >= 0 }
            .sorted { $0.timestamp < $1.timestamp }
        guard let latest = points.last,
              now.timeIntervalSince(latest.timestamp) <= accountSampleFreshness else { return nil }
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        let midnight = Calendar.current.startOfDay(for: now)

        let last5h = measure(points, from: fiveHoursAgo, to: now)
        let today = measure(points, from: midnight, to: now)
        let sparklineStart = now.addingTimeInterval(-Double(sparklineHours) * 3600)
        var hourly = [Double](repeating: 0, count: sparklineHours)
        _ = measure(points, from: sparklineStart, to: now) { end, credits in
            let hoursAgo = Int(now.timeIntervalSince(end) / 3600)
            if hoursAgo >= 0, hoursAgo < sparklineHours {
                hourly[sparklineHours - 1 - hoursAgo] += credits
            }
        }
        return Snapshot(
            last5h: last5h.totals,
            today: today.totals,
            hourlyCredits: hourly,
            scannedAt: now,
            scannedFiles: points.count,
            source: .accountTotal,
            last5hCoverage: last5h.coverage,
            todayCoverage: today.coverage
        )
    }

    /// Credits used in `start...end`: the total's growth over each span between
    /// two samples. A span that crosses `start` counts in proportion to its
    /// time inside the window when short, and not at all when long; a fall in
    /// the total (a new billing cycle) cannot be measured. Either leaves the
    /// figure a lower bound, as does a last sample older than a short span.
    private static func measure(
        _ points: [(timestamp: Date, usage: Double)],
        from start: Date,
        to end: Date,
        onSpan: (Date, Double) -> Void = { _, _ in }
    ) -> (totals: KiroUsageTotals, coverage: Coverage) {
        var totals = KiroUsageTotals()
        var complete = true
        var measuredFrom: Date?
        for (before, after) in zip(points, points.dropFirst()) where after.timestamp > start {
            let span = after.timestamp.timeIntervalSince(before.timestamp)
            guard span > 0 else { continue }
            let growth = after.usage - before.usage
            guard growth >= -roundingTolerance else {
                complete = false
                continue
            }
            let credits: Double
            if before.timestamp >= start {
                credits = max(0, growth)
                measuredFrom = measuredFrom ?? before.timestamp
            } else if span <= maximumSplitSpan {
                credits = max(0, growth) * after.timestamp.timeIntervalSince(start) / span
                measuredFrom = measuredFrom ?? start
            } else {
                continue
            }
            totals.add(credits: credits)
            onSpan(after.timestamp, credits)
        }
        guard let measuredFrom, let last = points.last else { return (totals, .pending) }
        if measuredFrom > start || end.timeIntervalSince(last.timestamp) > maximumSplitSpan {
            complete = false
        }
        return (totals, complete ? .complete : .partial)
    }

    /// Billing totals Kiro IDE logged for `profile` (its GetUsageLimits
    /// replies). Logs last written before `since` cannot reach a window.
    static func accountLogSamples(
        root: String,
        profile: String,
        since: Date,
        now: Date
    ) -> [(timestamp: Date, usage: Double)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let files = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys
        )
        var samples: [(timestamp: Date, usage: Double)] = []
        while let url = files?.nextObject() as? URL {
            guard url.lastPathComponent == "q-client.log",
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  (values.contentModificationDate ?? .distantPast) >= since,
                  let lines = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in lines.split(whereSeparator: \.isNewline) {
                guard line.contains("GetUsageLimitsCommand"),
                      let separator = line.range(of: " [info] ") else { continue }
                let prefix = String(line[..<separator.lowerBound])
                guard let timestamp = parseLogTimestamp(prefix), timestamp >= since, timestamp <= now,
                      let data = String(line[separator.upperBound...]).data(using: .utf8),
                      let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (envelope["input"] as? [String: Any])?["profileArn"] as? String == profile,
                      let output = envelope["output"] as? [String: Any],
                      let breakdowns = output["usageBreakdownList"] as? [[String: Any]],
                      let breakdown = breakdowns.first(where: { (($0["resourceType"] as? String)?.lowercased() == "credit") }),
                      let usage = preciseNumber(breakdown, preciseKey: "currentUsageWithPrecision", fallbackKey: "currentUsage"),
                      usage.isFinite, usage >= 0 else { continue }
                samples.append((timestamp, usage))
            }
        }
        return samples
    }

    private static func parseLogTimestamp(_ prefix: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.date(from: prefix)
    }

    private static func preciseNumber(
        _ value: [String: Any], preciseKey: String, fallbackKey: String
    ) -> Double? {
        if let number = value[preciseKey] as? NSNumber { return number.doubleValue }
        if let number = value[fallbackKey] as? NSNumber { return number.doubleValue }
        if let string = value[preciseKey] as? String { return Double(string) }
        if let string = value[fallbackKey] as? String { return Double(string) }
        return nil
    }

    private static func parseCLIUsage(_ data: Data) -> [CachedUsage]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = root["session_id"] as? String, !sessionID.isEmpty else { return nil }
        let state = root["session_state"] as? [String: Any]
        let metadata = state?["conversation_metadata"] as? [String: Any]
        let turns = metadata?["user_turn_metadatas"] as? [[String: Any]] ?? []
        return turns.enumerated().compactMap { index, turn in
            guard let rawTimestamp = turn["end_timestamp"] as? String,
                  let timestamp = parseISO8601(rawTimestamp),
                  let metering = turn["metering_usage"] as? [[String: Any]] else { return nil }
            let values = metering.filter { ($0["unit"] as? String)?.lowercased() == "credit" }
                .compactMap { ($0["value"] as? NSNumber)?.doubleValue }
            guard !values.isEmpty, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            let credits = values.reduce(0, +)
            guard credits.isFinite else { return nil }
            return CachedUsage(id: "cli:\(sessionID):\(index):\(rawTimestamp)", timestamp: timestamp, credits: credits)
        }
    }

    private static func consumeNewLines(path: String, into entry: inout FileCache.FileEntry) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { handle.closeFile() }
        handle.seek(toFileOffset: entry.consumedBytes)
        var fragment = Data()

        while true {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            var data = fragment
            data.append(chunk)
            var lineStart = data.startIndex
            for index in data.indices where data[index] == 0x0A {
                apply(line: Data(data[lineStart..<index]), to: &entry)
                lineStart = data.index(after: index)
            }
            fragment = Data(data[lineStart..<data.endIndex])
            entry.consumedBytes += UInt64(data.count - fragment.count)
        }

        if !fragment.isEmpty, let item = parseUsageSummary(String(data: fragment, encoding: .utf8) ?? "") {
            if entry.seenIDs.insert(item.id).inserted {
                entry.events.append(CachedUsage(id: item.id, timestamp: item.timestamp, credits: item.credits))
            }
            entry.consumedBytes += UInt64(fragment.count)
        }
        return true
    }

    private static func apply(line data: Data, to entry: inout FileCache.FileEntry) {
        guard let item = parseUsageSummary(String(data: data, encoding: .utf8) ?? ""),
              entry.seenIDs.insert(item.id).inserted else { return }
        entry.events.append(CachedUsage(id: item.id, timestamp: item.timestamp, credits: item.credits))
    }

    static func parseUsageSummary(_ line: String) -> (id: String, timestamp: Date, credits: Double)? {
        guard line.contains("\"usage_summary\""), line.contains("\"credit\"") else { return nil }
        guard let data = line.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = root["id"] as? String,
              let rawTimestamp = root["timestamp"] as? String,
              let timestamp = parseISO8601(rawTimestamp),
              let payload = root["payload"] as? [String: Any],
              payload["type"] as? String == "usage_summary",
              let summaries = payload["promptTurnSummaries"] as? [[String: Any]] else { return nil }
        let credits = summaries.reduce(0.0) { total, item in
            guard item["unit"] as? String == "credit" else { return total }
            return total + ((item["usage"] as? NSNumber)?.doubleValue ?? 0)
        }
        guard credits.isFinite, credits >= 0 else { return nil }
        return (id, timestamp, credits)
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainFormatter = ISO8601DateFormatter()

    static func parseISO8601(_ raw: String) -> Date? {
        fractionalFormatter.date(from: raw) ?? plainFormatter.date(from: raw)
    }

    /// One window's figure: "—" until measured, "≥" when a lower bound.
    public static func formatWindow(_ totals: KiroUsageTotals, coverage: Coverage) -> String {
        switch coverage {
        case .pending: return "—"
        case .partial: return "≥" + formatCredits(totals.credits)
        case .complete: return formatCredits(totals.credits)
        }
    }

    public static func formatCredits(_ credits: Double) -> String {
        guard credits.isFinite else { return "0" }
        if credits >= 1000 {
            return String(format: "%.1fK", credits / 1000)
                .replacingOccurrences(of: ".0K", with: "K")
        }
        return String(format: credits >= 100 ? "%.0f" : "%.2f", credits)
            .replacingOccurrences(of: #"\.00$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(\.\d)0$"#, with: "$1", options: .regularExpression)
    }
}
