import Foundation

/// A hook Kiro CLI ran.
///
/// Kiro CLI's V3 harness, its default for chat since 3.0, runs the hook files
/// in ~/.kiro/hooks in every session and, for a session started with an
/// agent (`kiro-cli --agent codeisland`), that agent's hooks as well
/// (kiro.dev/docs/hooks.md, kiro.dev/docs/custom-agents/configuration-reference.md).
/// CodeIsland's are in both places: its V3 files, and the agent file V2 needs.
public enum KiroHookPayload {
    /// How far apart the island takes two deliveries of one stdin for the
    /// two copies of one event. Kiro starts both of an event's hooks within
    /// moments of each other, while its Stop carries nothing that tells one
    /// turn's from the next (no reply, no turn id): a longer window would
    /// take the end of a quick next turn for a copy, and leave the card
    /// working.
    public static let repeatWindow: TimeInterval = 1

    /// Whether this delivery may be one of two copies of one event, which the
    /// island tells apart by the stdin's digest. Both copies of a V3 event
    /// read the same stdin, which names the event in PascalCase also for a
    /// hook listed under V2's camelCase trigger (kirodotdev/Kiro#12163). V2
    /// runs the agent's hooks alone, and names its events in camelCase.
    public static func mayArriveTwice(source: String?, payload: [String: Any]) -> Bool {
        guard SessionSnapshot.normalizedSupportedSource(source) == "kiro",
              let event = payload["hook_event_name"] as? String, !event.isEmpty else { return false }
        return EventNormalizer.normalize(event) == event
    }

    public static func isPermissionRequest(source: String?, eventName: String) -> Bool {
        SessionSnapshot.normalizedSupportedSource(source) == "kiro"
            && EventNormalizer.normalize(eventName) == "PermissionRequest"
    }

    /// A request mirrored from Kiro's terminal. The hook finishes without a
    /// decision so Kiro can present its own approval prompt.
    public struct NativeApproval: Equatable, Sendable {
        public let tool: String?
        public let toolUseID: String?
        public let parameters: String?

        init(event: HookEvent) {
            tool = event.toolName
            toolUseID = event.toolUseId
            parameters = Self.formattedParameters(event.toolInput)
        }

        func matches(_ event: HookEvent) -> Bool {
            if let toolUseID, let eventID = event.toolUseId { return toolUseID == eventID }
            guard let tool, event.toolName == tool else { return false }
            if let parameters, let finished = Self.formattedParameters(event.toolInput) {
                return parameters == finished
            }
            return true
        }

        private static func formattedParameters(_ input: [String: Any]?) -> String? {
            guard let input, !input.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

extension HookEvent {
    public var isKiroPermissionRequest: Bool {
        KiroHookPayload.isPermissionRequest(source: rawJSON["_source"] as? String, eventName: eventName)
    }
}
