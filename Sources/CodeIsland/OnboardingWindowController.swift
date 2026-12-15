import AppKit
import CodeIslandCore
import SwiftUI

// MARK: - First-Launch Policy

enum OnboardingPolicy {
    static func shouldAutoPresent(
        defaults: UserDefaults = .standard,
        fm: FileManager = .default,
        isIsolated: Bool = RuntimeEnvironment.isIsolated,
        isRunningTests: Bool = RuntimeEnvironment.isRunningTests,
        hasPreviewArg: Bool = ProcessInfo.processInfo.arguments.contains("--preview")
    ) -> Bool {
        guard !isIsolated, !isRunningTests, !hasPreviewArg else { return false }
        if defaults.bool(forKey: SettingsKey.hasCompletedOnboarding) {
            return false
        }
        // Returning users who already have both bridge & persisted sessions on disk
        // won't be ambushed on upgrade; they can still open the wizard anytime from
        // Settings -> General or the menu bar.
        let home = NSHomeDirectory()
        let hasExistingInstall = fm.fileExists(atPath: home + "/.codeisland/codeisland-bridge")
            && fm.fileExists(atPath: home + "/.codeisland/sessions.json")
        if hasExistingInstall {
            defaults.set(true, forKey: SettingsKey.hasCompletedOnboarding)
            return false
        }
        return true
    }
}

// MARK: - Window Controller

@MainActor
final class OnboardingWindowController {
    static let shared = OnboardingWindowController()
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    weak var appState: AppState?

    func show(appState: AppState?) {
        self.appState = appState ?? self.appState
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = SettingsWindowController.bundleAppIcon()

        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let content = OnboardingWizardView(appState: self.appState) { [weak self] in
            self?.close()
        }
        let hostingView = NSHostingView(rootView: content)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.backgroundColor = .windowBackgroundColor
        win.contentView = hostingView
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        clearCloseObserver()
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appState?.clearOnboardingDemoSession()
                self?.window = nil
                self?.clearCloseObserver()
                DispatchQueue.main.async {
                    if NSApp.windows.filter({ $0.isVisible && $0.canBecomeMain }).isEmpty {
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
            }
        }

        self.window = win
    }

    func close() {
        window?.close()
    }

    private func clearCloseObserver() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }
}

// MARK: - 3-Step Onboarding Wizard View

private struct OnboardingToolChoice: Identifiable {
    var id: String { source }
    let source: String
    let name: String
    let configPath: String
    let detected: Bool
}

private struct OnboardingWizardView: View {
    var appState: AppState?
    let onFinish: () -> Void

    @ObservedObject private var l10n = L10n.shared
    @AppStorage(SettingsKey.defaultSource) private var defaultSource = SettingsDefaults.defaultSource
    @AppStorage(SettingsKey.completionNotificationStyle) private var completionStyle = "expand"
    @AppStorage(SettingsKey.soundEnabled) private var soundEnabled = SettingsDefaults.soundEnabled
    @AppStorage(SettingsKey.showMultiMascotSquad) private var showMultiMascotSquad = SettingsDefaults.showMultiMascotSquad

    @State private var step = 0
    @State private var tools: [OnboardingToolChoice] = []
    @State private var selectedSources: Set<String> = []
    @State private var applyingTools = false
    @State private var toolInstallFailed = false

    enum DemoState: Equatable {
        case idle
        case waiting
        case approved
        case denied
    }
    @State private var demoState: DemoState = .idle

    private let featuredMascots: [(name: String, source: String, subtitle: String)] = [
        ("Clawd", "claude", "Claude Code"),
        ("Dex", "codex", "Codex"),
        ("CursorBot", "cursor", "Cursor"),
        ("Gemini", "gemini", "Gemini CLI"),
        ("Kiro", "kiro", "Kiro"),
        ("KimiBot", "kimi", "Kimi Code"),
        ("QwenBot", "qwen", "Qwen Code"),
        ("OpBot", "opencode", "OpenCode"),
        ("Droid", "droid", "Factory"),
        ("ClineBot", "cline", "Cline"),
        ("Grok", "grok", "Grok CLI"),
        ("Pi", "pi", "Pi"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Top welcome banner & progress bar
            headerBar
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 14)

            Divider()

            // Step content
            Group {
                switch step {
                case 0: toolsStep.disabled(applyingTools)
                case 1: styleStep
                default: demoStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider()

            // Footer navigation
            footerBar
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 600, height: 500)
        .onAppear { scanTools() }
    }

    // MARK: Header

    private var headerBar: some View {
        HStack(spacing: 14) {
            MascotView(source: defaultSource, status: step == 2 && demoState == .waiting ? .waitingApproval : .processing, size: 38)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.85))
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(l10n["onboarding_title"])
                    .font(.system(size: 16, weight: .bold))
                Text(stepSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                stepBadge(index: 0, label: "1")
                stepConnector(active: step >= 1)
                stepBadge(index: 1, label: "2")
                stepConnector(active: step >= 2)
                stepBadge(index: 2, label: "3")
            }
        }
    }

    private var stepSubtitle: String {
        switch step {
        case 0: return l10n["onboarding_step1_subtitle"]
        case 1: return l10n["onboarding_step2_subtitle"]
        default: return l10n["onboarding_step3_subtitle"]
        }
    }

    private func stepBadge(index: Int, label: String) -> some View {
        let current = step == index
        let done = step > index
        return ZStack {
            Circle()
                .fill(done ? Color.green : (current ? Color.accentColor : Color.secondary.opacity(0.2)))
                .frame(width: 22, height: 22)
            if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(current ? .white : .secondary)
            }
        }
    }

    private func stepConnector(active: Bool) -> some View {
        Capsule()
            .fill(active ? Color.green.opacity(0.75) : Color.secondary.opacity(0.25))
            .frame(width: 16, height: 2)
    }

    // MARK: Step 1 — Scan & Select AI Tools

    private var toolsStep: some View {
        let detected = tools.filter(\.detected)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(String(format: l10n["onboarding_detected_count"], detected.count))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if !detected.isEmpty {
                    Button(l10n["onboarding_select_all"]) {
                        selectedSources = Set(detected.map(\.source))
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
            }

            if detected.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(l10n["onboarding_none_detected"])
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(detected) { tool in
                            toolRow(tool)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Text(l10n["onboarding_step1_footer_hint"])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if toolInstallFailed {
                Text(l10n["install_failed"])
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }
        }
    }

    private func toolRow(_ tool: OnboardingToolChoice) -> some View {
        let isOn = Binding<Bool>(
            get: { selectedSources.contains(tool.source) },
            set: { newValue in
                if newValue { selectedSources.insert(tool.source) }
                else { selectedSources.remove(tool.source) }
            }
        )
        return HStack(spacing: 10) {
            if let icon = cliIcon(source: tool.source, size: 22) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 22, height: 22)
            } else {
                MascotView(source: tool.source, status: .idle, size: 20)
                    .frame(width: 22, height: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(tool.name)
                    .font(.system(size: 12.5, weight: .medium))
                Text(tool.configPath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    // MARK: Step 2 — Mascot & Notification Style

    private var styleStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l10n["onboarding_pick_mascot"])
                .font(.system(size: 12, weight: .semibold))

            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(featuredMascots, id: \.source) { item in
                    let selected = defaultSource == item.source
                    Button {
                        defaultSource = item.source
                    } label: {
                        VStack(spacing: 4) {
                            MascotView(source: item.source, status: selected ? .processing : .idle, size: 28)
                                .frame(height: 30)
                            Text(item.name)
                                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.18) : Color.black.opacity(0.75))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.12), lineWidth: selected ? 1.5 : 0.75)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(l10n["completion_notification"])
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Picker("", selection: $completionStyle) {
                        Text(l10n["completion_style_expand"]).tag("expand")
                        Text(l10n["completion_style_glance"]).tag("glance")
                        Text(l10n["completion_style_off"]).tag("off")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }

                Toggle(l10n["multi_mascot_squad_title"], isOn: $showMultiMascotSquad)
                    .font(.system(size: 12))

                Toggle(l10n["enable_sound"], isOn: $soundEnabled)
                    .font(.system(size: 12))
                    .onChange(of: soundEnabled) { _, on in
                        if on { SoundManager.shared.play(cue: "8bit_start") }
                    }
            }
        }
    }

    // MARK: Step 3 — Live Simulated Approval Demo

    private var demoStep: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 4)

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.88))
                    .frame(width: 260, height: 74)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                demoState == .waiting
                                    ? Color.orange.opacity(0.7)
                                    : (demoState == .approved || demoState == .denied ? Color.green.opacity(0.7) : Color.white.opacity(0.16)),
                                lineWidth: 1.2
                            )
                    )
                HStack(spacing: 14) {
                    MascotView(
                        source: defaultSource,
                        status: demoState == .waiting ? .waitingApproval : (demoState == .idle ? .processing : .idle),
                        size: 36,
                        completedAt: (demoState == .approved || demoState == .denied) ? Date() : nil
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CodeIsland-Demo")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("Bash · npm test -- --watch=false")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }
            }

            VStack(spacing: 6) {
                Text(l10n["onboarding_demo_title"])
                    .font(.system(size: 14, weight: .semibold))
                Text(l10n["onboarding_demo_desc"])
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 430)
            }

            Button {
                triggerSimulatedApproval()
            } label: {
                Label(
                    demoState == .waiting ? l10n["onboarding_demo_waiting"] : l10n["onboarding_demo_send"],
                    systemImage: demoState == .waiting ? "hourglass" : "sparkles"
                )
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(demoState == .waiting || appState == nil)

            if demoState == .approved || demoState == .denied {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(demoState == .approved ? l10n["onboarding_demo_approved"] : l10n["onboarding_demo_denied"])
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.green)
                }
                .transition(.opacity.combined(with: .scale))
            }

            Spacer(minLength: 4)
        }
        .animation(.easeInOut(duration: 0.2), value: demoState)
    }

    // MARK: Footer

    private var footerBar: some View {
        HStack {
            if step > 0 {
                Button(l10n["onboarding_back"]) {
                    withAnimation(.easeInOut(duration: 0.2)) { step -= 1 }
                }
                .buttonStyle(.bordered)
            } else {
                Button(l10n["onboarding_skip"]) {
                    finishOnboarding()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if applyingTools {
                ProgressView().controlSize(.small)
            }
            if step < 2 {
                Button(l10n["onboarding_next"]) {
                    if step == 0 {
                        applySelectedTools()
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) { step += 1 }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(l10n["onboarding_finish"]) {
                    finishOnboarding()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(applyingTools)
    }

    // MARK: Actions

    private func scanTools() {
        var list: [OnboardingToolChoice] = ConfigInstaller.allCLIs.map { cli in
            OnboardingToolChoice(
                source: cli.source,
                name: cli.name,
                configPath: cli.displayConfigPath,
                detected: ConfigInstaller.cliExists(source: cli.source)
            )
        }
        let extras: [(String, String, String)] = [
            ("opencode", "OpenCode", "~/.config/opencode/config.json"),
            ("mimo", "MiMo Code / Xiaomi MiMo", "~/.config/mimocode/plugins/codeisland.js"),
            ("aiwork", "AiWork", ConfigInstaller.aiworkDisplayConfigPath),
            ("aiwork-cli", "AiWork CLI", ConfigInstaller.aiworkCliDisplayConfigPath),
        ]
        for (source, name, path) in extras {
            list.append(OnboardingToolChoice(
                source: source,
                name: name,
                configPath: path,
                detected: ConfigInstaller.cliExists(source: source)
            ))
        }
        tools = list
        selectedSources = Set(
            list.filter { $0.detected && ConfigInstaller.hookIntent(for: $0.source) != .uninstalled }
                .map(\.source)
        )
    }

    private func applySelectedTools() {
        guard !applyingTools else { return }
        applyingTools = true
        toolInstallFailed = false
        let detected = tools.filter(\.detected).map(\.source)
        let chosen = selectedSources
        Task { @MainActor in
            let succeeded = await Task.detached(priority: .userInitiated) {
                ConfigInstaller.applyOnboardingSelection(detectedSources: detected, selectedSources: chosen)
            }.value
            if detected.contains("aiwork") || detected.contains("aiwork-cli") {
                appState?.pruneDisabledAiWorkSessions()
                appState?.startAiWorkWatcher()
            }
            applyingTools = false
            toolInstallFailed = !succeeded
            if succeeded {
                withAnimation(.easeInOut(duration: 0.2)) { step += 1 }
            }
        }
    }

    private func triggerSimulatedApproval() {
        guard let appState else { return }
        demoState = .waiting
        appState.triggerOnboardingSimulatedApproval(source: defaultSource) { approved in
            Task { @MainActor in
                demoState = approved ? .approved : .denied
            }
        }
    }

    private func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: SettingsKey.hasCompletedOnboarding)
        appState?.clearOnboardingDemoSession()
        onFinish()
    }
}
