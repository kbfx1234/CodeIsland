import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Health Models

enum HookHealthSeverity: Int, Comparable, Sendable {
    case ok = 0
    case warning = 1
    case error = 2

    static func < (lhs: HookHealthSeverity, rhs: HookHealthSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct HookHealthCheckItem: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case socket
        case bridge
        case jsonValidity
        case stalePaths
        case legacyConflicts
    }

    let id: Kind
    let severity: HookHealthSeverity
    let titleKey: String
    let detail: String
    let affectedPaths: [String]
    let affectedSources: [String]
    let canAutoFix: Bool
}

struct HookHealthReport: Equatable, Sendable {
    let checks: [HookHealthCheckItem]
    let activeCount: Int
    let userDisabledCount: Int
    let checkedAt: Date

    var overallSeverity: HookHealthSeverity {
        checks.map(\.severity).max() ?? .ok
    }

    var fixableChecks: [HookHealthCheckItem] {
        checks.filter { $0.severity != .ok && $0.canAutoFix }
    }

    var issueCount: Int {
        checks.filter { $0.severity != .ok }.count
    }
}

// MARK: - Inspector Engine

enum HookHealthInspector {
    /// Inspects the entire local hook installation and returns a structured
    /// traffic-light report. Read-only and safe to run on demand.
    @MainActor
    static func inspect(
        fm: FileManager = .default,
        defaults: UserDefaults = .standard,
        l10n: L10n = .shared
    ) -> HookHealthReport {
        let socketProblem = HookSocketHealth.shared.problem
        let checks: [HookHealthCheckItem] = [
            inspectSocket(problem: socketProblem, l10n: l10n),
            inspectBridgeAndScript(
                bridgePath: ConfigInstaller.bridgeBinaryPath,
                scriptPath: ConfigInstaller.hookScriptFilePath,
                expectedVersion: ConfigInstaller.currentHookScriptVersion,
                fm: fm,
                l10n: l10n
            ),
            inspectJSONConfigs(fm: fm, defaults: defaults, l10n: l10n),
            inspectStaleOrMissingHooks(fm: fm, defaults: defaults, l10n: l10n),
            inspectLegacyConflicts(fm: fm, defaults: defaults, l10n: l10n),
        ]

        let allSources = allManagedSources()
        var active = 0
        var disabled = 0
        for source in allSources where ConfigInstaller.cliExists(source: source) {
            if ConfigInstaller.hookIntent(for: source, defaults: defaults) == .uninstalled {
                disabled += 1
            } else if ConfigInstaller.isInstalled(source: source) {
                active += 1
            }
        }

        return HookHealthReport(
            checks: checks,
            activeCount: active,
            userDisabledCount: disabled,
            checkedAt: Date()
        )
    }

    /// Runs a targeted auto-fix for a single check while strictly respecting
    /// `.uninstalled` three-state user intent.
    @MainActor
    @discardableResult
    static func fix(
        _ kind: HookHealthCheckItem.Kind,
        report: HookHealthReport,
        fm: FileManager = .default,
        defaults: UserDefaults = .standard
    ) -> Bool {
        switch kind {
        case .socket:
            HookSocketHealth.shared.retryIfDown()
            return HookSocketHealth.shared.problem == nil

        case .bridge:
            ConfigInstaller.repairBridgeAndScript(fm: fm)
            return true

        case .jsonValidity:
            // Never blindly overwrite malformed user JSON — reveal in Finder instead.
            return false

        case .stalePaths:
            ConfigInstaller.repairBridgeAndScript(fm: fm)
            let targetSources = report.checks.first(where: { $0.id == .stalePaths })?.affectedSources ?? []
            var anyFixed = false
            for source in targetSources {
                guard ConfigInstaller.hookIntent(for: source, defaults: defaults) != .uninstalled else {
                    continue
                }
                if ConfigInstaller.repairPrimaryHooks(source: source) {
                    if ConfigInstaller.hookIntent(for: source, defaults: defaults) == .untouched {
                        ConfigInstaller.setHookIntent(.installed, for: source, defaults: defaults)
                    }
                    anyFixed = true
                }
            }
            if !targetSources.isEmpty {
                _ = ConfigInstaller.verifyAndRepair()
            }
            return anyFixed

        case .legacyConflicts:
            for path in ConfigInstaller.legacyFilePaths where fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
            let targetSources = report.checks.first(where: { $0.id == .legacyConflicts })?.affectedSources ?? []
            for source in targetSources {
                let intent = ConfigInstaller.hookIntent(for: source, defaults: defaults)
                if intent == .uninstalled {
                    if let cli = ConfigInstaller.allCLIs.first(where: { $0.source == source }) {
                        ConfigInstaller.stripLegacyHooksFromDisabledCLI(cli, fm: fm)
                    }
                } else {
                    _ = ConfigInstaller.repairPrimaryHooks(source: source)
                }
            }
            return true
        }
    }

    /// Runs all auto-fixable repairs in one pass. Returns the count of repaired checks.
    @MainActor
    static func fixAll(
        report: HookHealthReport,
        fm: FileManager = .default,
        defaults: UserDefaults = .standard
    ) -> Int {
        var fixed = 0
        for check in report.fixableChecks {
            if fix(check.id, report: report, fm: fm, defaults: defaults) {
                fixed += 1
            }
        }
        return fixed
    }

    // MARK: - Individual Checks (internal for unit testing)

    static func inspectSocket(
        problem: HookSocketHealth.Problem?,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        guard let problem else {
            return HookHealthCheckItem(
                id: .socket,
                severity: .ok,
                titleKey: "hook_health_socket_title",
                detail: l10n["hook_health_socket_ok"],
                affectedPaths: [],
                affectedSources: [],
                canAutoFix: false
            )
        }
        let path: String
        switch problem {
        case .heldByOtherUser(let p, _, _), .cannotListen(let p):
            path = p
        }
        return HookHealthCheckItem(
            id: .socket,
            severity: .error,
            titleKey: "hook_health_socket_title",
            detail: HookSocketProblemRow.detail(problem, l10n: l10n),
            affectedPaths: [path],
            affectedSources: [],
            canAutoFix: true
        )
    }

    static func inspectBridgeAndScript(
        bridgePath: String,
        scriptPath: String,
        expectedVersion: Int,
        fm: FileManager = .default,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        var errors: [String] = []
        var warnings: [String] = []
        var affected: [String] = []

        // Bridge binary
        if !fm.fileExists(atPath: bridgePath) {
            errors.append(l10n["hook_health_bridge_missing"])
            affected.append(bridgePath)
        } else {
            if !fm.isExecutableFile(atPath: bridgePath) {
                errors.append(l10n["hook_health_bridge_not_exec"])
                affected.append(bridgePath)
            }
            if hasQuarantineAttribute(bridgePath) {
                warnings.append(l10n["hook_health_bridge_quarantine"])
                affected.append(bridgePath)
            }
            if hasOpenPermissions(bridgePath, fm: fm) {
                warnings.append(l10n["hook_health_bridge_perms"])
                affected.append(bridgePath)
            }
        }

        // Hook script
        if !fm.fileExists(atPath: scriptPath) {
            errors.append(l10n["hook_health_script_missing"])
            affected.append(scriptPath)
        } else {
            if !fm.isExecutableFile(atPath: scriptPath) {
                errors.append(l10n["hook_health_script_not_exec"])
                affected.append(scriptPath)
            }
            if let data = fm.contents(atPath: scriptPath),
               let content = String(data: data, encoding: .utf8),
               !content.contains("# CodeIsland hook v\(expectedVersion)") {
                warnings.append(l10n["hook_health_script_outdated"])
                affected.append(scriptPath)
            }
        }

        let uniquePaths = Array(NSOrderedSet(array: affected).compactMap { $0 as? String })
        if !errors.isEmpty {
            return HookHealthCheckItem(
                id: .bridge,
                severity: .error,
                titleKey: "hook_health_bridge_title",
                detail: (errors + warnings).joined(separator: " · "),
                affectedPaths: uniquePaths,
                affectedSources: [],
                canAutoFix: true
            )
        }
        if !warnings.isEmpty {
            return HookHealthCheckItem(
                id: .bridge,
                severity: .warning,
                titleKey: "hook_health_bridge_title",
                detail: warnings.joined(separator: " · "),
                affectedPaths: uniquePaths,
                affectedSources: [],
                canAutoFix: true
            )
        }
        return HookHealthCheckItem(
            id: .bridge,
            severity: .ok,
            titleKey: "hook_health_bridge_title",
            detail: l10n["hook_health_bridge_ok"],
            affectedPaths: [],
            affectedSources: [],
            canAutoFix: false
        )
    }

    static func inspectJSONConfigs(
        fm: FileManager = .default,
        defaults: UserDefaults = .standard,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        var candidates: [(name: String, path: String)] = []
        for cli in ConfigInstaller.allCLIs where isJSONBackedFormat(cli.format) {
            guard ConfigInstaller.cliExists(source: cli.source),
                  ConfigInstaller.hookIntent(for: cli.source, defaults: defaults) != .uninstalled
            else { continue }
            candidates.append((cli.name, cli.fullPath))
            if cli.source == "kiro" {
                candidates += ConfigInstaller.kiroGlobalHookFiles(kiroRoot: ConfigInstaller.kiroRoot(for: cli))
                    .map { (cli.name, $0.path) }
            }
        }
        for extra in ConfigInstaller.extraConfigDirCLIs() where isJSONBackedFormat(extra.format) {
            guard ConfigInstaller.hookIntent(for: extra.source, defaults: defaults) != .uninstalled else { continue }
            candidates.append((extra.name, extra.fullPath))
        }
        if ConfigInstaller.cliExists(source: "opencode"),
           ConfigInstaller.hookIntent(for: "opencode", defaults: defaults) != .uninstalled {
            let home = NSHomeDirectory()
            let jsonc = home + "/.config/opencode/opencode.jsonc"
            let json = home + "/.config/opencode/opencode.json"
            let legacy = home + "/.config/opencode/config.json"
            if fm.fileExists(atPath: jsonc) { candidates.append(("OpenCode", jsonc)) }
            else if fm.fileExists(atPath: json) { candidates.append(("OpenCode", json)) }
            else if fm.fileExists(atPath: legacy) { candidates.append(("OpenCode", legacy)) }
        }
        return inspectJSONFiles(candidates, fm: fm, l10n: l10n)
    }

    /// Pure testable helper that validates a list of JSON / JSONC config files.
    static func inspectJSONFiles(
        _ candidates: [(name: String, path: String)],
        fm: FileManager = .default,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        var invalidNames: [String] = []
        var invalidPaths: [String] = []

        for item in candidates {
            guard fm.fileExists(atPath: item.path),
                  let data = fm.contents(atPath: item.path),
                  let raw = String(data: data, encoding: .utf8),
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if ConfigInstaller.parseJSONConfig(at: item.path, fm: fm) == nil {
                invalidNames.append(item.name)
                invalidPaths.append(item.path)
            }
        }

        if invalidPaths.isEmpty {
            return HookHealthCheckItem(
                id: .jsonValidity,
                severity: .ok,
                titleKey: "hook_health_json_title",
                detail: l10n["hook_health_json_ok"],
                affectedPaths: [],
                affectedSources: [],
                canAutoFix: false
            )
        }

        return HookHealthCheckItem(
            id: .jsonValidity,
            severity: .error,
            titleKey: "hook_health_json_title",
            detail: String(format: l10n["hook_health_json_invalid"], invalidNames.joined(separator: ", ")),
            affectedPaths: invalidPaths,
            affectedSources: [],
            canAutoFix: false
        )
    }

    static func inspectStaleOrMissingHooks(
        fm: FileManager = .default,
        defaults: UserDefaults = .standard,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        var problemNames: [String] = []
        var problemSources: [String] = []
        var problemPaths: [String] = []

        for cli in ConfigInstaller.allCLIs {
            guard cli.format != .none, cli.source != "dsh",
                  ConfigInstaller.cliExists(source: cli.source),
                  ConfigInstaller.hookIntent(for: cli.source, defaults: defaults) != .uninstalled
            else { continue }

            var configPaths = [cli.fullPath]
            var hasIssue = false
            if cli.source == "kiro" {
                let kiroRoot = ConfigInstaller.kiroRoot(for: cli)
                configPaths += ConfigInstaller.kiroGlobalHookFiles(kiroRoot: kiroRoot).map(\.path)
                hasIssue = !ConfigInstaller.isKiroGlobalHooksInstalled(kiroRoot: kiroRoot, fm: fm)
            }
            for path in configPaths where isJSONBackedFormat(cli.format) && !hasIssue {
                let hooks = ConfigInstaller.parseJSONConfig(at: path, fm: fm)?[cli.configKey]
                let commands: [String]
                if let grouped = hooks as? [String: Any] {
                    commands = extractOurHookCommands(from: grouped)
                } else if cli.format == .kiroAgent, let listed = hooks as? [[String: Any]] {
                    commands = listed.flatMap(commandsInEntry).filter(isOurCommand)
                } else {
                    continue
                }
                if commands.contains(where: { !commandExecutableExists($0, fm: fm) }) {
                    hasIssue = true
                }
            }

            if !hasIssue && !ConfigInstaller.isInstalled(source: cli.source) {
                // Respect intentionally partial user-pruned JSON hooks (#182)
                let preserved: Bool
                if cli.source == "kiro" {
                    preserved = ConfigInstaller.hookConfigurationHealth(source: cli.source, installed: false) == .partial
                } else if isJSONBackedFormat(cli.format),
                   let root = ConfigInstaller.parseJSONConfig(at: cli.fullPath, fm: fm),
                   let hooks = root[cli.configKey] as? [String: Any] {
                    preserved = ConfigInstaller.shouldPreservePartialHooks(hooks: hooks, events: cli.events)
                } else {
                    preserved = false
                }
                if !preserved {
                    hasIssue = true
                }
            }

            if hasIssue {
                problemNames.append(cli.name)
                problemSources.append(cli.source)
                problemPaths.append(contentsOf: configPaths)
            }
        }

        // Plugin-based tools (OpenCode / MiMo)
        for (source, name) in [("opencode", "OpenCode"), ("mimo", "MiMo Code")] {
            guard ConfigInstaller.cliExists(source: source),
                  ConfigInstaller.hookIntent(for: source, defaults: defaults) != .uninstalled,
                  !ConfigInstaller.isInstalled(source: source) else { continue }
            problemNames.append(name)
            problemSources.append(source)
        }

        if problemSources.isEmpty {
            return HookHealthCheckItem(
                id: .stalePaths,
                severity: .ok,
                titleKey: "hook_health_paths_title",
                detail: l10n["hook_health_paths_ok"],
                affectedPaths: [],
                affectedSources: [],
                canAutoFix: false
            )
        }

        return HookHealthCheckItem(
            id: .stalePaths,
            severity: .warning,
            titleKey: "hook_health_paths_title",
            detail: String(format: l10n["hook_health_paths_issue"], problemNames.joined(separator: ", ")),
            affectedPaths: problemPaths,
            affectedSources: problemSources,
            canAutoFix: true
        )
    }

    static func inspectLegacyConflicts(
        fm: FileManager = .default,
        defaults: UserDefaults = .standard,
        l10n: L10n = .shared
    ) -> HookHealthCheckItem {
        var labels: [String] = []
        var paths: [String] = []
        var sources: [String] = []

        // 1. Legacy binaries/scripts left in ~/.claude/hooks/
        for legacyPath in ConfigInstaller.legacyFilePaths where fm.fileExists(atPath: legacyPath) {
            labels.append((legacyPath as NSString).lastPathComponent)
            paths.append(legacyPath)
        }

        // 2. Legacy hook entries (`vibenotch` / `vibe-island` / `vibeisland`),
        //    deprecated `async` keys, or duplicate CodeIsland handlers.
        for cli in ConfigInstaller.allCLIs where isJSONBackedFormat(cli.format) {
            guard ConfigInstaller.cliExists(source: cli.source),
                  let root = ConfigInstaller.parseJSONConfig(at: cli.fullPath, fm: fm),
                  let hooks = root[cli.configKey] as? [String: Any] else { continue }
            if hasLegacyOrDuplicateHookEntries(in: hooks) {
                labels.append(cli.name)
                paths.append(cli.fullPath)
                sources.append(cli.source)
            }
        }

        if labels.isEmpty {
            return HookHealthCheckItem(
                id: .legacyConflicts,
                severity: .ok,
                titleKey: "hook_health_legacy_title",
                detail: l10n["hook_health_legacy_ok"],
                affectedPaths: [],
                affectedSources: [],
                canAutoFix: false
            )
        }

        return HookHealthCheckItem(
            id: .legacyConflicts,
            severity: .warning,
            titleKey: "hook_health_legacy_title",
            detail: String(format: l10n["hook_health_legacy_found"], labels.joined(separator: ", ")),
            affectedPaths: paths,
            affectedSources: sources,
            canAutoFix: true
        )
    }

    // MARK: - Command & Entry Parsers (internal for unit tests)

    static func extractOurHookCommands(from hooks: [String: Any]) -> [String] {
        var commands: [String] = []
        for (_, value) in hooks {
            guard let entries = value as? [[String: Any]] else { continue }
            for entry in entries {
                for cmd in commandsInEntry(entry) where isOurCommand(cmd) {
                    commands.append(cmd)
                }
            }
        }
        return commands
    }

    static func hasLegacyOrDuplicateHookEntries(in hooks: [String: Any]) -> Bool {
        for (_, value) in hooks {
            guard let entries = value as? [[String: Any]] else { continue }
            var ourCountInEvent = 0
            for entry in entries {
                let cmds = commandsInEntry(entry)
                let ourCmds = cmds.filter { isOurCommand($0) }
                if !ourCmds.isEmpty {
                    ourCountInEvent += 1
                    if ourCmds.contains(where: { isLegacyCommand($0) }) {
                        return true
                    }
                    if let nested = entry["hooks"] as? [[String: Any]],
                       nested.contains(where: { $0["async"] != nil }) {
                        return true
                    }
                    if entry["async"] != nil {
                        return true
                    }
                }
            }
            if ourCountInEvent > 1 {
                return true
            }
        }
        return false
    }

    static func commandExecutableExists(_ command: String, fm: FileManager = .default) -> Bool {
        guard let executable = leadingExecutablePath(from: command) else { return false }
        return fm.isExecutableFile(atPath: executable)
    }

    static func leadingExecutablePath(from command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let token: String
        if trimmed.hasPrefix("\"") {
            let rest = trimmed.dropFirst()
            if let endQuote = rest.firstIndex(of: "\"") {
                token = String(rest[..<endQuote])
            } else {
                token = String(rest)
            }
        } else if trimmed.hasPrefix("'") {
            let rest = trimmed.dropFirst()
            if let endQuote = rest.firstIndex(of: "'") {
                token = String(rest[..<endQuote])
            } else {
                token = String(rest)
            }
        } else {
            token = String(trimmed.split(separator: " ", maxSplits: 1).first ?? "")
        }
        guard !token.isEmpty else { return nil }
        if token == "~" { return NSHomeDirectory() }
        if token.hasPrefix("~/") { return NSHomeDirectory() + "/" + token.dropFirst(2) }
        return token
    }

    private static func commandsInEntry(_ entry: [String: Any]) -> [String] {
        var result: [String] = []
        if let cmd = entry["command"] as? String { result.append(cmd) }
        if let bash = entry["bash"] as? String { result.append(bash) }
        if let action = entry["action"] as? [String: Any],
           let cmd = action["command"] as? String { result.append(cmd) }
        if let nested = entry["hooks"] as? [[String: Any]] {
            for item in nested {
                if let cmd = item["command"] as? String { result.append(cmd) }
                if let bash = item["bash"] as? String { result.append(bash) }
            }
        }
        return result
    }

    private static func isOurCommand(_ cmd: String) -> Bool {
        let lower = cmd.lowercased()
        return lower.contains("codeisland")
            || ConfigInstaller.legacyHookTokens.contains(where: lower.contains)
    }

    private static func isLegacyCommand(_ cmd: String) -> Bool {
        let lower = cmd.lowercased()
        return ConfigInstaller.legacyHookTokens.contains(where: lower.contains)
            || lower.contains("/.claude/hooks/codeisland-")
    }

    private static func hasQuarantineAttribute(_ path: String) -> Bool {
        getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0
    }

    private static func hasOpenPermissions(_ path: String, fm: FileManager) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let posix = (attrs[.posixPermissions] as? NSNumber)?.uint16Value else { return false }
        return (posix & 0o077) != 0
    }

    private static func isJSONBackedFormat(_ format: HookFormat) -> Bool {
        switch format {
        case .claude, .nested, .flat, .traeIDE, .copilot, .kiroAgent, .antigravityNamed, .zcode, .minimaxPlugin:
            return true
        case .traecli, .kimi, .none, .cline, .hermes:
            return false
        }
    }

    private static func allManagedSources() -> [String] {
        ConfigInstaller.allCLIs.map(\.source) + ["opencode", "mimo", "aiwork", "aiwork-cli"]
    }
}

// MARK: - Settings -> Hooks Self-Check Card UI

struct HookHealthCardView: View {
    let report: HookHealthReport
    let onRefresh: () -> Void
    let onFixOne: (HookHealthCheckItem.Kind) -> Void
    let onFixAll: () -> Void
    @ObservedObject private var l10n = L10n.shared
    @State private var showAllChecks = false

    private var trafficColor: Color {
        switch report.overallSeverity {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private var trafficIcon: String {
        switch report.overallSeverity {
        case .ok: return "checkmark.seal.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var headline: String {
        switch report.overallSeverity {
        case .ok:
            return l10n["hook_health_all_ok"]
        case .warning:
            return String(format: l10n["hook_health_warnings_count"], report.issueCount)
        case .error:
            return String(format: l10n["hook_health_errors_count"], report.issueCount)
        }
    }

    private var visibleChecks: [HookHealthCheckItem] {
        if showAllChecks || report.overallSeverity == .ok {
            return report.checks
        }
        return report.checks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Traffic-light header
            HStack(spacing: 10) {
                Image(systemName: trafficIcon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(trafficColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.system(size: 13, weight: .semibold))
                    Text(String(
                        format: l10n["hook_health_intent_summary"],
                        report.activeCount,
                        report.userDisabledCount
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(l10n["hook_health_recheck"])

                if !report.fixableChecks.isEmpty {
                    Button(action: onFixAll) {
                        Label(
                            String(format: l10n["hook_health_fix_all"], report.fixableChecks.count),
                            systemImage: "wrench.and.screwdriver.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(trafficColor)
                    .controlSize(.small)
                }
            }

            Divider()

            // Structured check items
            VStack(alignment: .leading, spacing: 7) {
                ForEach(visibleChecks) { item in
                    checkRow(item)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func checkRow(_ item: HookHealthCheckItem) -> some View {
        let dotColor: Color = {
            switch item.severity {
            case .ok: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }()

        return HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text(l10n[item.titleKey])
                    .font(.system(size: 12, weight: .medium))
                Text(item.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(item.severity == .ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            if item.severity != .ok {
                if item.canAutoFix {
                    Button(l10n["hook_health_fix_one"]) {
                        onFixOne(item.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else if let firstPath = item.affectedPaths.first {
                    Button(l10n["hook_health_reveal"]) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: firstPath)])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
    }
}
