import Foundation

/// What a workspace group's header row represents, mirrored from the owning
/// Mac's `workspaceGroups.headerStyle` setting.
///
/// The phone does not own this preference. It follows whichever Mac published
/// the list, so one account's two Macs can render differently in an aggregated
/// list without either overriding the other.
public enum MobileWorkspaceGroupHeaderStyle: String, CaseIterable, Sendable {
    /// The group's anchor workspace is drawn as the header and gets no row.
    case anchor
    /// The header is a container; every member keeps its own row.
    case container

    /// What a Mac that never published the field means. Older hosts predate
    /// the setting and always drew the anchor as the header.
    public static let legacyDefault: MobileWorkspaceGroupHeaderStyle = .anchor

    /// Whether members are drawn beneath a header that owns no workspace.
    public var rendersHeaderAsContainer: Bool { self == .container }

    /// Tolerant parse for the wire value, accepting the same `folder` /
    /// `session` synonyms the Mac's own config parser takes. An unknown or
    /// absent value falls back to ``legacyDefault`` rather than failing the
    /// whole list decode.
    public init(wireValue: String?) {
        guard let raw = wireValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            self = Self.legacyDefault
            return
        }
        switch raw.lowercased() {
        case "container", "folder":
            self = .container
        case "anchor", "session":
            self = .anchor
        default:
            self = Self.legacyDefault
        }
    }
}
