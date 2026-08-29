import Foundation

/// What a workspace group's header row represents in the sidebar.
///   - ``anchor`` — the group's anchor workspace is drawn as the header and
///     gets no row of its own. Clicking the header focuses that workspace,
///     and the header's unread badge counts only the anchor.
///   - ``container`` — the header is a container. Every member, the anchor
///     included, keeps its own row; clicking the header toggles collapse
///     instead of focusing a workspace, and the badge reflects the group.
///
/// The anchor keeps its role as the group's stable row identity in both
/// styles. This setting changes only what the sidebar draws and what a click
/// on the header does, never ordering, persistence, or drag identity.
public enum WorkspaceGroupHeaderStyle: String, CaseIterable, Sendable, Identifiable, SettingCodable {
    case anchor
    case container

    public var id: String { rawValue }

    /// Whether members are drawn as rows beneath a header that owns no
    /// workspace of its own.
    public var rendersHeaderAsContainer: Bool { self == .container }

    /// Tolerant parse used by every configuration surface (`cmux.json`,
    /// `settings.json`, the control socket): trims whitespace and accepts
    /// the `folder` / `session` synonyms case-insensitively, so the setting
    /// reads naturally from a hand-edited config.
    public init?(rawString: String?) {
        guard let raw = rawString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "anchor", "session":
            self = .anchor
        case "container", "folder":
            self = .container
        default:
            return nil
        }
    }

    public static func decodeFromUserDefaults(_ raw: Any?) -> WorkspaceGroupHeaderStyle? {
        guard let string = raw as? String else { return nil }
        return WorkspaceGroupHeaderStyle(rawString: string)
    }

    public func encodeForUserDefaults() -> Any { rawValue }

    public static func decodeFromJSON(_ raw: Any?) -> WorkspaceGroupHeaderStyle? {
        guard let string = raw as? String else { return nil }
        return WorkspaceGroupHeaderStyle(rawString: string)
    }

    public func encodeForJSON() -> Any { rawValue }
}
