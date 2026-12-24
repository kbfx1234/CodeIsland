import CodeIslandCore
import Foundation
import SwiftUI

// MARK: - Dual Concentric Quota Ring

/// Compact concentric dual ring: outer ring represents the short 5-hour window,
/// inner ring represents the 7-day weekly window. Falls back to a single ring
/// when `innerPercent` is nil (e.g. monthly credit quotas such as Kiro).
struct DualQuotaRing: View {
    let outerPercent: Double
    let outerColor: Color
    let innerPercent: Double?
    let innerColor: Color
    var size: CGFloat = 13

    private var outerLineWidth: CGFloat {
        size <= 14 ? 2.0 : max(2.2, size * 0.13)
    }

    private var innerLineWidth: CGFloat {
        size <= 14 ? 1.6 : max(1.8, size * 0.11)
    }

    private var innerDiameter: CGFloat {
        max(4, size - outerLineWidth * 2 - (size <= 14 ? 2.2 : 3.4))
    }

    var body: some View {
        ZStack {
            // Outer ring (5h / primary)
            Circle()
                .stroke(Color.white.opacity(0.16), lineWidth: outerLineWidth)
            Circle()
                .trim(from: 0, to: clampedFraction(outerPercent))
                .stroke(outerColor, style: StrokeStyle(lineWidth: outerLineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))

            // Inner ring (7d / secondary)
            if let innerPercent {
                Circle()
                    .stroke(Color.white.opacity(0.13), lineWidth: innerLineWidth)
                    .frame(width: innerDiameter, height: innerDiameter)
                Circle()
                    .trim(from: 0, to: clampedFraction(innerPercent))
                    .stroke(innerColor, style: StrokeStyle(lineWidth: innerLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: innerDiameter, height: innerDiameter)
            }
        }
        .frame(width: size, height: size)
    }

    private func clampedFraction(_ percent: Double) -> CGFloat {
        CGFloat(min(max(percent / 100.0, 0), 1))
    }
}

// MARK: - Unified Pace & Severity Helpers

enum QuotaPaceCalculator {
    static func elapsedFraction(
        resetsAt: Date?,
        windowSeconds: TimeInterval,
        now: Date = Date()
    ) -> Double? {
        guard let resetsAt, windowSeconds > 0 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        let elapsed = 1.0 - remaining / windowSeconds
        return min(max(elapsed, 0), 1)
    }

    static func pace(
        percent: Double,
        resetsAt: Date?,
        windowSeconds: TimeInterval,
        now: Date = Date()
    ) -> ClaudeQuotaLimit.Pace? {
        guard let resetsAt, resetsAt > now,
              let elapsed = elapsedFraction(resetsAt: resetsAt, windowSeconds: windowSeconds, now: now),
              elapsed >= ClaudeQuotaLimit.paceMinElapsed else { return nil }
        let points = percent - elapsed * 100
        let rounded = points.rounded()
        let tone: ClaudeQuotaLimit.Pace.Tone = abs(rounded) <= ClaudeQuotaLimit.paceNeutralPoints
            ? .neutral
            : (rounded > 0 ? .ahead : .behind)
        let projected = percent / elapsed
        var exhaustsIn: TimeInterval?
        if percent < 100, projected > 100 {
            let rate = percent / (elapsed * windowSeconds)
            if rate > 0 {
                exhaustsIn = (100 - percent) / rate
            }
        }
        return ClaudeQuotaLimit.Pace(
            points: points,
            duration: points / 100 * windowSeconds,
            projectedPercent: projected,
            exhaustsIn: exhaustsIn,
            tone: tone
        )
    }

    static func severityColor(percent: Double, explicitLevel: ClaudeQuotaLimit.Level? = nil) -> Color {
        if let explicitLevel {
            switch explicitLevel {
            case .critical: return Color(red: 1.0, green: 0.4, blue: 0.4)
            case .warning: return Color(red: 1.0, green: 0.7, blue: 0.28)
            case .normal: break
            }
        }
        if percent >= 90 { return Color(red: 1.0, green: 0.4, blue: 0.4) }
        if percent >= 80 { return Color(red: 1.0, green: 0.7, blue: 0.28) }
        return Color.white.opacity(0.86)
    }
}

// MARK: - Quota Threshold Alerts (80% / 90%)

struct QuotaThresholdAlert: Identifiable, Equatable, Sendable {
    enum Severity: Int, Comparable, Sendable {
        case warning = 80
        case critical = 90

        static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    let id: String
    let providerId: String
    let providerName: String
    let windowKey: String
    let windowLabel: String
    let percent: Double
    let severity: Severity
    let resetsAt: Date?
    let triggeredAt: Date
}

/// Pure, deterministic threshold tracker that fires once per `(provider, window, resetCycle)`
/// when usage crosses 80% or 90%, and re-arms on window rollover or hysteresis drop (-5%).
struct QuotaThresholdAlertTracker: Sendable {
    struct WindowSample: Equatable, Sendable {
        let providerId: String
        let providerName: String
        let windowKey: String
        let windowLabel: String
        let percent: Double
        let resetsAt: Date?
    }

    static let hysteresisDrop: Double = 5.0

    private struct WindowState: Equatable, Sendable {
        var resetBucket: Int64?
        var highestAlertedThreshold: Int
    }

    private var states: [String: WindowState] = [:]

    /// Evaluates current quota samples and returns newly crossed alerts (at most one
    /// per window per evaluation — if usage jumps straight past 90%, only 90% fires).
    mutating func evaluate(
        samples: [WindowSample],
        now: Date = Date()
    ) -> [QuotaThresholdAlert] {
        var emitted: [QuotaThresholdAlert] = []
        for sample in samples {
            let key = "\(sample.providerId):\(sample.windowKey)"
            let bucket = sample.resetsAt.map { Int64(($0.timeIntervalSince1970 / 600.0).rounded()) }
            var state = states[key] ?? WindowState(resetBucket: bucket, highestAlertedThreshold: 0)

            // New reset window re-arms alerts cleanly.
            if state.resetBucket != bucket {
                state = WindowState(resetBucket: bucket, highestAlertedThreshold: 0)
            }

            // Hysteresis re-arm if usage fell meaningfully below the alerted threshold.
            if state.highestAlertedThreshold >= 90, sample.percent < 90 - Self.hysteresisDrop {
                state.highestAlertedThreshold = sample.percent >= 80 - Self.hysteresisDrop ? 80 : 0
            } else if state.highestAlertedThreshold >= 80, sample.percent < 80 - Self.hysteresisDrop {
                state.highestAlertedThreshold = 0
            }

            let crossed: QuotaThresholdAlert.Severity?
            if sample.percent >= 90 {
                crossed = .critical
            } else if sample.percent >= 80 {
                crossed = .warning
            } else {
                crossed = nil
            }

            if let severity = crossed, severity.rawValue > state.highestAlertedThreshold {
                state.highestAlertedThreshold = severity.rawValue
                let alert = QuotaThresholdAlert(
                    id: "\(key):\(severity.rawValue):\(bucket ?? 0)",
                    providerId: sample.providerId,
                    providerName: sample.providerName,
                    windowKey: sample.windowKey,
                    windowLabel: sample.windowLabel,
                    percent: sample.percent,
                    severity: severity,
                    resetsAt: sample.resetsAt,
                    triggeredAt: now
                )
                emitted.append(alert)
            }

            states[key] = state
        }
        return emitted
    }

    mutating func reset() {
        states.removeAll()
    }
}

/// Observable holder attached to `AppState` that surfaces active quota threshold alerts
/// without interrupting approvals or questions.
@MainActor
@Observable
final class QuotaAlertManager {
    private(set) var activeAlert: QuotaThresholdAlert?
    @ObservationIgnored private var tracker = QuotaThresholdAlertTracker()
    @ObservationIgnored private var dismissTask: Task<Void, Never>?

    func evaluate(
        claude: ClaudeQuotaSnapshot?,
        codex: CodexQuotaSnapshot?,
        kiro: KiroAccountUsageSnapshot?,
        enabled: Bool,
        now: Date = Date()
    ) {
        guard enabled else {
            dismiss()
            return
        }

        var samples: [QuotaThresholdAlertTracker.WindowSample] = []

        if let claude {
            for limit in claude.ordered where !limit.hasReset(now: now) {
                let label: String
                switch limit.kind {
                case .session: label = "5h"
                case .weeklyAll: label = "7d"
                case .weeklyScoped: label = limit.scopeLabel ?? "7d"
                }
                samples.append(.init(
                    providerId: "claude",
                    providerName: "Claude",
                    windowKey: limit.kind.rawValue,
                    windowLabel: label,
                    percent: limit.percent,
                    resetsAt: limit.resetsAt
                ))
            }
        }

        if let codex {
            if let pct = codex.fiveHour.usedPercent {
                samples.append(.init(
                    providerId: "codex",
                    providerName: "Codex",
                    windowKey: "fiveHour",
                    windowLabel: "5h",
                    percent: pct * 100.0,
                    resetsAt: codex.fiveHour.resetAt
                ))
            }
            if let pct = codex.weekly.usedPercent {
                samples.append(.init(
                    providerId: "codex",
                    providerName: "Codex",
                    windowKey: "weekly",
                    windowLabel: "7d",
                    percent: pct * 100.0,
                    resetsAt: codex.weekly.resetAt
                ))
            }
        }

        if let kiro {
            samples.append(.init(
                providerId: "kiro",
                providerName: "Kiro",
                windowKey: "account",
                windowLabel: "Credits",
                percent: kiro.percentageUsed,
                resetsAt: kiro.resetAt
            ))
        }

        let newAlerts = tracker.evaluate(samples: samples, now: now)
        guard let highest = newAlerts.max(by: {
            if $0.severity != $1.severity { return $0.severity < $1.severity }
            return $0.percent < $1.percent
        }) else { return }

        present(highest)
    }

    func present(_ alert: QuotaThresholdAlert, autoDismissAfter seconds: TimeInterval = 14) {
        activeAlert = alert
        dismissTask?.cancel()
        guard seconds > 0 else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.activeAlert?.id == alert.id {
                self?.activeAlert = nil
            }
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        activeAlert = nil
    }
}

// MARK: - Unified Multi-Provider Data Model

struct UnifiedQuotaWindow: Identifiable {
    let id: String
    let label: String
    let percent: Double
    let resetsAt: Date?
    let windowSeconds: TimeInterval?
    let explicitLevel: ClaudeQuotaLimit.Level?
    let isSurplus: Bool
    let customSubtitle: String?

    func elapsedFraction(now: Date) -> Double? {
        guard let windowSeconds else { return nil }
        return QuotaPaceCalculator.elapsedFraction(resetsAt: resetsAt, windowSeconds: windowSeconds, now: now)
    }

    func pace(now: Date) -> ClaudeQuotaLimit.Pace? {
        guard let windowSeconds else { return nil }
        return QuotaPaceCalculator.pace(percent: percent, resetsAt: resetsAt, windowSeconds: windowSeconds, now: now)
    }

    var accentColor: Color {
        if explicitLevel == .normal && isSurplus && percent < 80 {
            return Color(red: 0.42, green: 0.85, blue: 0.58)
        }
        return QuotaPaceCalculator.severityColor(percent: percent, explicitLevel: explicitLevel)
    }
}

struct UnifiedQuotaProvider: Identifiable {
    let id: String
    let name: String
    let badge: String?
    let accent: Color
    let windows: [UnifiedQuotaWindow]
    let outerRingWindow: UnifiedQuotaWindow?
    let innerRingWindow: UnifiedQuotaWindow?
    let localSummary: String?
    let isStale: Bool
    let statusMessage: String?
    /// Explains `localSummary` on hover when its figures need it.
    var localSummaryHelp: String? = nil

    var peakPercent: Double? {
        windows.map(\.percent).max()
    }
}

/// The Kiro 5-hour and today figures as text, shared by the footer and the
/// detail panel.
enum KiroUsageText {
    static func summary(_ usage: KiroUsageScanner.Snapshot, l10n: L10n) -> String {
        String(format: l10n["kiro_usage_local_5h"], KiroUsageScanner.formatWindow(usage.last5h, coverage: usage.last5hCoverage))
            + " · "
            + String(format: l10n["kiro_usage_local_today"], KiroUsageScanner.formatWindow(usage.today, coverage: usage.todayCoverage))
    }

    /// Where the figures come from and, when they are not exact, why.
    static func help(_ usage: KiroUsageScanner.Snapshot, l10n: L10n) -> String? {
        guard usage.source == .accountTotal else { return nil }
        var lines = [l10n["kiro_account_window_source"]]
        let coverages = [usage.last5hCoverage, usage.todayCoverage]
        if coverages.contains(.partial) { lines.append(l10n["kiro_window_partial_hint"]) }
        if coverages.contains(.pending) { lines.append(l10n["kiro_window_pending_hint"]) }
        return lines.joined(separator: "\n")
    }
}

enum UnifiedQuotaBuilder {
    static func build(
        claudeSnapshot: ClaudeQuotaSnapshot?,
        claudeError: ClaudeQuotaClientError?,
        claudeUsage: ClaudeUsageScanner.Snapshot?,
        showClaudeQuota: Bool,
        showUsageStats: Bool,
        codexSnapshot: CodexQuotaSnapshot?,
        codexPlanType: String?,
        codexLocalUsage: CodexUsageScanner.Snapshot?,
        codexError: CodexQuotaFetchError?,
        kiroAccount: KiroAccountUsageSnapshot?,
        kiroIsUsingCache: Bool,
        kiroUsage: KiroUsageScanner.Snapshot?,
        l10n: L10n,
        now: Date = Date()
    ) -> [UnifiedQuotaProvider] {
        var providers: [UnifiedQuotaProvider] = []

        // 1. Claude
        let hasClaudeUsage = showUsageStats && claudeUsage.map { !($0.last5h.isEmpty && $0.today.isEmpty) } == true
        if showClaudeQuota, let snap = claudeSnapshot {
            let windows = snap.ordered.map { limit -> UnifiedQuotaWindow in
                let label: String
                switch limit.kind {
                case .session: label = "5h"
                case .weeklyAll: label = l10n["quota_week"]
                case .weeklyScoped: label = limit.scopeLabel ?? l10n["quota_week"]
                }
                return UnifiedQuotaWindow(
                    id: "claude-\(limit.kind.rawValue)",
                    label: label,
                    percent: limit.percent,
                    resetsAt: limit.resetsAt,
                    windowSeconds: limit.kind.windowSeconds,
                    explicitLevel: limit.level,
                    isSurplus: ClaudeQuotaSelector.isSurplus(limit, now: now),
                    customSubtitle: nil
                )
            }
            let outer = windows.first { $0.id == "claude-session" } ?? windows.first
            let inner = windows.first { $0.id == "claude-weekly_all" }
                ?? windows.first { $0.id == "claude-weekly_scoped" }
            let localText: String? = hasClaudeUsage ? claudeUsage.map { u in
                let h5 = ClaudeUsageScanner.formatTokens(u.last5h.inputTokens + u.last5h.cacheCreationTokens + u.last5h.outputTokens)
                let td = ClaudeUsageScanner.formatTokens(u.today.inputTokens + u.today.cacheCreationTokens + u.today.outputTokens)
                return "5h \(h5) · \(l10n["usage_today"]) \(td)"
            } : nil
            providers.append(UnifiedQuotaProvider(
                id: "claude",
                name: "Claude",
                badge: nil,
                accent: Color(red: 0.91, green: 0.56, blue: 0.36),
                windows: windows,
                outerRingWindow: outer,
                innerRingWindow: inner?.id == outer?.id ? nil : inner,
                localSummary: localText,
                isStale: claudeError != nil,
                statusMessage: claudeError != nil ? l10n["quota_stale"] : nil
            ))
        } else if hasClaudeUsage, let u = claudeUsage {
            let h5 = ClaudeUsageScanner.formatTokens(u.last5h.inputTokens + u.last5h.cacheCreationTokens + u.last5h.outputTokens)
            let td = ClaudeUsageScanner.formatTokens(u.today.inputTokens + u.today.cacheCreationTokens + u.today.outputTokens)
            let errMsg: String? = (showClaudeQuota && claudeError != nil)
                ? ((claudeError == .unauthorized || claudeError == .noCredential) ? l10n["quota_login_needed"] : l10n["quota_unreachable"])
                : nil
            providers.append(UnifiedQuotaProvider(
                id: "claude",
                name: "Claude",
                badge: nil,
                accent: Color(red: 0.91, green: 0.56, blue: 0.36),
                windows: [],
                outerRingWindow: nil,
                innerRingWindow: nil,
                localSummary: "5h \(h5) · \(l10n["usage_today"]) \(td)",
                isStale: false,
                statusMessage: errMsg
            ))
        }

        // 2. Codex
        let hasCodexUsage = showUsageStats && codexLocalUsage.map { $0.last5h.totalTokens > 0 || $0.today.totalTokens > 0 } == true
        if let codex = codexSnapshot, (codex.fiveHour.hasReading || codex.weekly.hasReading) {
            var windows: [UnifiedQuotaWindow] = []
            if let pct = codex.fiveHour.usedPercent {
                windows.append(UnifiedQuotaWindow(
                    id: "codex-5h",
                    label: "5h",
                    percent: pct * 100.0,
                    resetsAt: codex.fiveHour.resetAt,
                    windowSeconds: CodexQuotaWindowKind.fiveHour.span,
                    explicitLevel: nil,
                    isSurplus: false,
                    customSubtitle: nil
                ))
            }
            if let pct = codex.weekly.usedPercent {
                windows.append(UnifiedQuotaWindow(
                    id: "codex-7d",
                    label: l10n["quota_week"],
                    percent: pct * 100.0,
                    resetsAt: codex.weekly.resetAt,
                    windowSeconds: CodexQuotaWindowKind.weekly.span,
                    explicitLevel: nil,
                    isSurplus: false,
                    customSubtitle: nil
                ))
            }
            let outer = windows.first { $0.id == "codex-5h" } ?? windows.first
            let inner = windows.first { $0.id == "codex-7d" }
            let localText: String? = hasCodexUsage ? codexLocalUsage.map { u in
                let h5 = ClaudeUsageScanner.formatTokens(u.last5h.totalTokens)
                let td = ClaudeUsageScanner.formatTokens(u.today.totalTokens)
                return "5h \(h5) · \(l10n["usage_today"]) \(td)"
            } : nil
            providers.append(UnifiedQuotaProvider(
                id: "codex",
                name: "Codex",
                badge: (codex.planType ?? codexPlanType)?.uppercased(),
                accent: Color(red: 0.42, green: 0.85, blue: 0.65),
                windows: windows,
                outerRingWindow: outer,
                innerRingWindow: inner?.id == outer?.id ? nil : inner,
                localSummary: localText,
                isStale: codexError != nil,
                statusMessage: codexError == .rateLimited ? l10n["quota_stale"] : nil
            ))
        } else if hasCodexUsage, let u = codexLocalUsage {
            let h5 = ClaudeUsageScanner.formatTokens(u.last5h.totalTokens)
            let td = ClaudeUsageScanner.formatTokens(u.today.totalTokens)
            providers.append(UnifiedQuotaProvider(
                id: "codex",
                name: "Codex",
                badge: codexPlanType?.uppercased(),
                accent: Color(red: 0.42, green: 0.85, blue: 0.65),
                windows: [],
                outerRingWindow: nil,
                innerRingWindow: nil,
                localSummary: "5h \(h5) · \(l10n["usage_today"]) \(td)",
                isStale: false,
                statusMessage: nil
            ))
        }

        // 3. Kiro
        let hasKiroLocal = showUsageStats && kiroUsage?.hasDisplayableUsage == true
        let kiroLocalText = kiroUsage.map { KiroUsageText.summary($0, l10n: l10n) }
        let kiroLocalHelp = kiroUsage.flatMap { KiroUsageText.help($0, l10n: l10n) }
        if showUsageStats, let account = kiroAccount {
            let subtitle = String(
                format: l10n["kiro_usage_account"],
                String(format: "%.2f", account.currentUsage),
                String(format: "%.2f", account.usageLimit)
            )
            let win = UnifiedQuotaWindow(
                id: "kiro-account",
                label: l10n["quota_credits"],
                percent: account.percentageUsed,
                resetsAt: account.resetAt,
                windowSeconds: nil,
                explicitLevel: nil,
                isSurplus: false,
                customSubtitle: subtitle
            )
            let localText: String? = hasKiroLocal ? kiroLocalText : nil
            providers.append(UnifiedQuotaProvider(
                id: "kiro",
                name: "Kiro",
                badge: account.currentOverages > 0 ? "+\(String(format: "%.1f", account.currentOverages))" : nil,
                accent: Color(red: 0.65, green: 0.52, blue: 1.0),
                windows: [win],
                outerRingWindow: win,
                innerRingWindow: nil,
                localSummary: localText,
                isStale: kiroIsUsingCache,
                statusMessage: kiroIsUsingCache ? l10n["kiro_billing_cache"] : nil,
                localSummaryHelp: hasKiroLocal ? kiroLocalHelp : nil
            ))
        } else if hasKiroLocal, let localText = kiroLocalText {
            providers.append(UnifiedQuotaProvider(
                id: "kiro",
                name: "Kiro",
                badge: nil,
                accent: Color(red: 0.65, green: 0.52, blue: 1.0),
                windows: [],
                outerRingWindow: nil,
                innerRingWindow: nil,
                localSummary: localText,
                isStale: false,
                statusMessage: nil,
                localSummaryHelp: kiroLocalHelp
            ))
        }

        return providers
    }
}

// MARK: - Alert Banner View

/// Lightweight dismissible banner shown at the top of the expanded panel when
/// a provider crosses 80% or 90% quota usage.
struct QuotaThresholdAlertBanner: View {
    let alert: QuotaThresholdAlert
    let onInspect: () -> Void
    let onDismiss: () -> Void
    @ObservedObject private var l10n = L10n.shared

    private var accent: Color {
        alert.severity == .critical
            ? Color(red: 1.0, green: 0.4, blue: 0.4)
            : Color(red: 1.0, green: 0.72, blue: 0.28)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: alert.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent)

            VStack(alignment: .leading, spacing: 1) {
                Text(String(
                    format: l10n["quota_alert_title"],
                    alert.providerName,
                    alert.windowLabel,
                    Int(alert.percent.rounded())
                ))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)

                if let resetsAt = alert.resetsAt,
                   let cd = ClaudeQuotaFormat.countdown(until: resetsAt) {
                    Text(String(format: l10n["quota_alert_resets_in"], cd))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: onInspect) {
                Text(l10n["quota_alert_details"])
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(accent.opacity(0.18)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.white.opacity(0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(l10n["dismiss"])
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(accent.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(accent.opacity(0.32), lineWidth: 0.75)
                )
        )
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

// MARK: - Unified Multi-Provider Quota Detail Panel

/// Expanded multi-provider breakdown rendered below the clickable footer bar.
struct UnifiedQuotaDetailPanel: View {
    let providers: [UnifiedQuotaProvider]
    let claudeUsage: ClaudeUsageScanner.Snapshot?
    let onRefresh: () -> Void
    let onClose: () -> Void
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(l10n["quota_panel_title"])
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                    Spacer(minLength: 4)
                    Button(action: onRefresh) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9, weight: .semibold))
                            Text(l10n["quota_panel_refresh"])
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.68))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: onClose) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.white.opacity(0.08)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(l10n["quota_panel_collapse"])
                }

                ForEach(providers) { provider in
                    providerCard(provider, now: now)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.045))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    private func providerCard(_ provider: UnifiedQuotaProvider, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(provider.accent)
                    .frame(width: 6, height: 6)
                Text(provider.name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                if let badge = provider.badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(provider.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(provider.accent.opacity(0.16)))
                }
                if provider.isStale {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(Color(red: 1.0, green: 0.7, blue: 0.28))
                        .help(provider.statusMessage ?? l10n["quota_stale"])
                }
                Spacer(minLength: 4)
                if let local = provider.localSummary {
                    Text(local)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                        .help(provider.localSummaryHelp ?? "")
                }
            }

            if !provider.windows.isEmpty {
                HStack(alignment: .center, spacing: 10) {
                    if let outer = provider.outerRingWindow {
                        DualQuotaRing(
                            outerPercent: outer.percent,
                            outerColor: outer.accentColor,
                            innerPercent: provider.innerRingWindow?.percent,
                            innerColor: provider.innerRingWindow?.accentColor ?? .white.opacity(0.7),
                            size: 24
                        )
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(provider.windows) { window in
                            windowRow(window, now: now)
                        }
                    }
                }
            } else if let msg = provider.statusMessage {
                Text(msg)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
                )
        )
    }

    private func windowRow(_ window: UnifiedQuotaWindow, now: Date) -> some View {
        let color = window.accentColor
        let pace = window.pace(now: now)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(window.label)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(minWidth: 34, alignment: .leading)

                GeometryReader { geo in
                    let width = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.14))
                        Capsule()
                            .fill(color)
                            .frame(width: width * CGFloat(min(max(window.percent / 100.0, 0), 1)))
                        if let elapsed = window.elapsedFraction(now: now) {
                            Rectangle()
                                .fill(Color.white.opacity(0.65))
                                .frame(width: 1.2, height: 8)
                                .offset(x: width * CGFloat(elapsed) - 0.6)
                        }
                    }
                }
                .frame(height: 5)

                Text(ClaudeQuotaFormat.percent(window.percent))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(color)
                    .frame(minWidth: 30, alignment: .trailing)

                if let resetsAt = window.resetsAt,
                   let cd = ClaudeQuotaFormat.countdown(until: resetsAt, now: now) {
                    Text("↻ \(cd)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.48))
                        .fixedSize()
                }
            }

            if let subtitle = window.customSubtitle {
                Text(subtitle)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            } else if let pace {
                Text(paceLine(pace))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(paceColor(pace.tone))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func paceLine(_ pace: ClaudeQuotaLimit.Pace) -> String {
        let points = "\(abs(Int(pace.points.rounded())))"
        let span = ClaudeQuotaFormat.duration(pace.duration)
        var parts: [String]
        switch pace.tone {
        case .ahead: parts = [String(format: l10n["quota_pace_ahead"], points, span)]
        case .behind: parts = [String(format: l10n["quota_pace_behind"], points, span)]
        case .neutral: parts = [l10n["quota_pace_even"]]
        }
        if let exhaustsIn = pace.exhaustsIn {
            parts.append(String(format: l10n["quota_pace_exhausts"], ClaudeQuotaFormat.duration(exhaustsIn)))
        } else {
            parts.append(String(format: l10n["quota_pace_projected"], ClaudeQuotaFormat.percent(pace.projectedPercent)))
        }
        return parts.joined(separator: " · ")
    }

    private func paceColor(_ tone: ClaudeQuotaLimit.Pace.Tone) -> Color {
        switch tone {
        case .ahead: return Color(red: 1.0, green: 0.7, blue: 0.28).opacity(0.9)
        case .behind: return Color(red: 0.42, green: 0.85, blue: 0.58).opacity(0.9)
        case .neutral: return Color.white.opacity(0.45)
        }
    }
}
