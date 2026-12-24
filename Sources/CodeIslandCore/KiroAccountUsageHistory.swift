import Foundation

/// Kiro account usage read at points in time. Kiro reports only the billing
/// cycle's running total (`_kiro/account/getUsage`), so the credits used in a
/// time window are how far that total grew across the window. CodeIsland
/// records a sample every time it reads the live total and keeps the samples
/// across launches, so the windows do not depend on Kiro IDE being open.
public struct KiroAccountUsageHistory: Codable, Equatable, Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        /// Kiro CLI's active profile ARN when the total was read, or "" when
        /// Kiro CLI has none. Totals of different accounts never mix.
        public let profile: String
        public let timestamp: Date
        public let usage: Double

        public init(profile: String, timestamp: Date, usage: Double) {
            self.profile = profile
            self.timestamp = timestamp
            self.usage = usage
        }
    }

    /// Long enough to keep the sample just before today's midnight.
    public static let retention: TimeInterval = 48 * 3600
    /// Samples of one profile closer together than this add nothing.
    public static let minimumSpacing: TimeInterval = 60
    public static let maximumSamples = 4000

    public private(set) var samples: [Sample]

    public init(samples: [Sample] = []) {
        self.samples = samples.sorted { $0.timestamp < $1.timestamp }
    }

    /// Adds a sample and drops the expired ones. False when the sample was not
    /// kept: not a usable total, or too close to the profile's previous one.
    @discardableResult
    public mutating func record(profile: String, usage: Double, at time: Date) -> Bool {
        guard usage.isFinite, usage >= 0 else { return false }
        if let last = samples.last(where: { $0.profile == profile }),
           abs(time.timeIntervalSince(last.timestamp)) < Self.minimumSpacing {
            return false
        }
        let index = samples.firstIndex { $0.timestamp > time } ?? samples.endIndex
        samples.insert(Sample(profile: profile, timestamp: time, usage: usage), at: index)
        let cutoff = time.addingTimeInterval(-Self.retention)
        samples.removeAll { $0.timestamp < cutoff }
        if samples.count > Self.maximumSamples {
            samples.removeFirst(samples.count - Self.maximumSamples)
        }
        return true
    }

    public func samples(for profile: String) -> [Sample] {
        samples.filter { $0.profile == profile }
    }
}
