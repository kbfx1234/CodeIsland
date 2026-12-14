import CodeIslandCore
import SwiftUI

// MARK: - Completion Rest Transition (Celebrate → Relax → Nap)

/// Natural post-completion rest lifecycle for an idle mascot.
/// Transitions smoothly from energetic celebration right after finishing a turn,
/// to a calm relaxed settle, and finally to a cozy napping state (`zZ`).
enum MascotRestPhase: Equatable, Sendable {
    case none
    case celebrating
    case relaxing
    case napping

    /// Seconds spent celebrating right after task completion.
    static let celebrateDuration: TimeInterval = 6.0
    /// Seconds from completion until the mascot settles into a nap.
    static let relaxEndDuration: TimeInterval = 30.0

    static func phase(
        for status: AgentStatus,
        completedAt: Date?,
        now: Date = Date()
    ) -> MascotRestPhase {
        guard status == .idle, let completedAt else { return .none }
        let elapsed = now.timeIntervalSince(completedAt)
        guard elapsed >= 0 else { return .celebrating }
        if elapsed < celebrateDuration {
            return .celebrating
        } else if elapsed < relaxEndDuration {
            return .relaxing
        } else {
            return .napping
        }
    }
}

/// Overlay + subtle motion applied around `MascotView` when a session has
/// recently completed and is transitioning through Celebrate → Relax → Nap.
struct MascotRestTransitionModifier: ViewModifier {
    let status: AgentStatus
    let completedAt: Date?
    let size: CGFloat
    @Environment(\.mascotAnimationsActive) private var animationsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if status == .idle, let completedAt {
            TimelineView(.periodic(from: .now, by: animationsActive ? 0.25 : 60.0)) { context in
                let now = context.date
                let phase = MascotRestPhase.phase(for: status, completedAt: completedAt, now: now)
                let t = now.timeIntervalSince(completedAt)
                decorated(content: content, phase: phase, t: t)
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func decorated(content: Content, phase: MascotRestPhase, t: TimeInterval) -> some View {
        switch phase {
        case .none:
            content

        case .celebrating:
            let hop: CGFloat = reduceMotion ? 0 : -abs(CGFloat(sin(t * 6.5))) * min(3.0, size * 0.12)
            let sparklePhase = (t * 2.4).truncatingRemainder(dividingBy: 1.0)
            content
                .offset(y: hop)
                .overlay(alignment: .top) {
                    if !reduceMotion {
                        HStack(spacing: max(2, size * 0.14)) {
                            sparkleDot(color: Color(red: 1.0, green: 0.85, blue: 0.35), phase: sparklePhase, lift: 4)
                            sparkleDot(color: Color(red: 0.42, green: 0.92, blue: 0.58), phase: (sparklePhase + 0.33).truncatingRemainder(dividingBy: 1.0), lift: 6)
                            sparkleDot(color: Color(red: 0.55, green: 0.82, blue: 1.0), phase: (sparklePhase + 0.66).truncatingRemainder(dividingBy: 1.0), lift: 4)
                        }
                        .offset(y: -3)
                        .allowsHitTesting(false)
                    }
                }

        case .relaxing:
            let sway: CGFloat = reduceMotion ? 0 : CGFloat(sin(t * 1.4)) * 0.7
            content
                .offset(y: sway)
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(Color(red: 0.42, green: 0.88, blue: 0.62).opacity(0.65))
                        .frame(width: max(3.5, size * 0.14), height: max(3.5, size * 0.14))
                        .offset(x: 1, y: 0)
                        .allowsHitTesting(false)
                }

        case .napping:
            let zPhase = reduceMotion ? 0.5 : (t * 0.42).truncatingRemainder(dividingBy: 1.0)
            let z2Phase = reduceMotion ? 0.5 : ((t * 0.42) + 0.5).truncatingRemainder(dividingBy: 1.0)
            content
                .opacity(0.86)
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        napGlyph("z", size: max(6.5, size * 0.28), phase: zPhase)
                        napGlyph("Z", size: max(7.5, size * 0.34), phase: z2Phase)
                            .offset(x: 3, y: -2)
                    }
                    .offset(x: 2, y: -2)
                    .allowsHitTesting(false)
                }
        }
    }

    private func sparkleDot(color: Color, phase: Double, lift: CGFloat) -> some View {
        let opacity = sin(phase * .pi)
        return Circle()
            .fill(color.opacity(opacity * 0.95))
            .frame(width: 3, height: 3)
            .offset(y: -CGFloat(phase) * lift)
    }

    private func napGlyph(_ glyph: String, size: CGFloat, phase: Double) -> some View {
        let opacity = reduceMotion ? 0.65 : sin(phase * .pi) * 0.85
        let rise = reduceMotion ? -2 : -CGFloat(phase) * 7.0
        let drift = reduceMotion ? 0 : CGFloat(sin(phase * .pi * 2)) * 1.5
        return Text(glyph)
            .font(.system(size: size, weight: .bold, design: .monospaced))
            .foregroundStyle(Color(red: 0.68, green: 0.78, blue: 1.0).opacity(opacity))
            .offset(x: drift, y: rise)
    }
}

// MARK: - Collapsed Multi-Mascot Squad

struct MascotSquadMember: Identifiable, Equatable {
    let id: String
    let source: String
    let status: AgentStatus
    let projectName: String
}

/// Pure selector picking up to `maxVisible` active sessions for the collapsed
/// bar's side-by-side mini mascot squad, ordered by urgency then recency.
enum MascotSquadSelection {
    static let defaultMaxVisible = 3

    static func select(
        from sessions: [String: SessionSnapshot],
        maxVisible: Int = defaultMaxVisible
    ) -> (members: [MascotSquadMember], overflow: Int) {
        let active = sessions.compactMap { (id, snap) -> (member: MascotSquadMember, priority: Int, lastActivity: Date)? in
            guard snap.status != .idle else { return nil }
            let priority: Int
            switch snap.status {
            case .waitingApproval: priority = 0
            case .waitingQuestion: priority = 1
            case .running: priority = 2
            case .processing: priority = 3
            case .idle: priority = 4
            }
            let member = MascotSquadMember(
                id: id,
                source: snap.mascotSource,
                status: snap.status,
                projectName: snap.displayName
            )
            return (member, priority, snap.lastActivity)
        }
        .sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
            return lhs.member.id < rhs.member.id
        }

        let cap = max(1, maxVisible)
        let visible = Array(active.prefix(cap).map(\.member))
        let overflow = max(0, active.count - visible.count)
        return (visible, overflow)
    }
}

/// Compact side-by-side mini pixel mascot group shown in the collapsed island
/// when 2+ agents are running simultaneously (`[🐾][🐾][🐾] +N`).
struct CompactMascotSquadView: View {
    let members: [MascotSquadMember]
    let overflow: Int
    var mascotSize: CGFloat = 17

    var body: some View {
        HStack(spacing: 3) {
            HStack(spacing: -2) {
                ForEach(members) { member in
                    ZStack(alignment: .bottomTrailing) {
                        MascotView(source: member.source, status: member.status, size: mascotSize)
                            .id("\(member.id)-\(member.source)")
                        Circle()
                            .fill(statusDotColor(for: member.status))
                            .frame(width: 4.5, height: 4.5)
                            .overlay(Circle().stroke(Color.black.opacity(0.85), lineWidth: 0.75))
                            .offset(x: 0.5, y: 0.5)
                    }
                    .frame(width: mascotSize + 1, height: mascotSize + 1)
                }
            }

            if overflow > 0 {
                Text("+\(overflow)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.4, green: 1.0, blue: 0.55))
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .fixedSize()
            }
        }
        .help(tooltipText)
    }

    private func statusDotColor(for status: AgentStatus) -> Color {
        switch status {
        case .waitingApproval, .waitingQuestion:
            return Color(red: 1.0, green: 0.7, blue: 0.28)
        case .running, .processing:
            return Color(red: 0.4, green: 1.0, blue: 0.5)
        case .idle:
            return Color.white.opacity(0.4)
        }
    }

    private var tooltipText: String {
        members.map { "\($0.projectName) (\($0.source))" }.joined(separator: " · ")
            + (overflow > 0 ? " +\(overflow)" : "")
    }
}
