import CmuxSettings
import CmuxWorkspaces
import Foundation

/// Resolves what a group header row represents, for one `WorkspaceGroupHeaderStyle`.
///
/// The AppKit table configuration and the SwiftUI row snapshot both build a
/// header from the same inputs, so the style decision lives here once instead
/// of in each of them. This value carries only identities and target id lists;
/// each caller applies them to whichever unread source it already holds.
///
/// The anchor remains the group's stable identity in both styles. Only what
/// the header *draws*, and what a click on it means, changes.
struct SidebarWorkspaceGroupHeaderProjection {
    /// Identity the native drag monitor publishes for this header.
    let dragIdentity: UUID
    /// Whether the header paints as the selected workspace.
    let isAnchorActive: Bool
    /// Whether the header participates in a multi-row selection.
    let isMultiSelected: Bool
    /// Workspaces whose unread counts sum into the header's badge.
    let badgeWorkspaceIds: [UUID]
    /// Target of the header's own "Mark Group as Read/Unread" actions.
    let groupReadTargetIds: [UUID]
    /// Target of "Mark All Workspaces in Group as Read/Unread".
    let markAllWorkspaceIds: [UUID]
    /// Workspaces consulted for the header's latest-notification dot.
    let latestNotificationWorkspaceIds: [UUID]

    /// Whether the header owns no workspace of its own, so a click should
    /// toggle collapse rather than focus a session.
    let rendersAsContainer: Bool

    /// In container style the header's read actions and its "mark all" action
    /// address the same set, so a menu should offer only one of them.
    var groupReadActionsDuplicateMarkAll: Bool {
        rendersAsContainer
    }

    init(
        group: WorkspaceGroup,
        headerStyle: WorkspaceGroupHeaderStyle,
        memberWorkspaceIds: [UUID],
        selectedWorkspaceId: UUID?,
        selectedWorkspaceIds: Set<UUID>
    ) {
        let liveAnchorId = group.liveAnchorWorkspaceId
        let anchorIds = liveAnchorId.map { [$0] } ?? []
        rendersAsContainer = headerStyle.rendersHeaderAsContainer

        if rendersAsContainer {
            // The header is a container: it owns no workspace, so it never
            // paints as a selected session, and every read/unread projection
            // addresses the whole membership. The durable group id is the
            // drag identity in every state, matching the row identity
            // `SidebarWorkspaceRenderItem` emits for a container header.
            dragIdentity = group.id
            isAnchorActive = false
            isMultiSelected = false
            badgeWorkspaceIds = memberWorkspaceIds
            groupReadTargetIds = memberWorkspaceIds
            markAllWorkspaceIds = memberWorkspaceIds
            latestNotificationWorkspaceIds = memberWorkspaceIds
        } else {
            // Anchor style: the header stands in for its anchor workspace.
            dragIdentity = group.isEmpty ? group.id : group.anchorWorkspaceId
            isAnchorActive = liveAnchorId.map { selectedWorkspaceId == $0 } ?? false
            isMultiSelected = (liveAnchorId.map { selectedWorkspaceIds.contains($0) } ?? false)
                && selectedWorkspaceIds.count > 1
            // Expanded: the anchor only, because members carry their own
            // indicators. Collapsed: the whole group, anchor included.
            badgeWorkspaceIds = group.isCollapsed ? memberWorkspaceIds : anchorIds
            groupReadTargetIds = anchorIds
            // "Mark all workspaces in group" targets the contained workspaces
            // only, never the anchor: the anchor is the group's own row, whose
            // read status is owned by the separate group read actions.
            markAllWorkspaceIds = memberWorkspaceIds.filter { memberId in
                liveAnchorId.map { $0 != memberId } ?? true
            }
            latestNotificationWorkspaceIds = anchorIds
        }
    }
}
