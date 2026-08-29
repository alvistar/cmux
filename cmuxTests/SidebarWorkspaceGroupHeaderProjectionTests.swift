import Foundation
import Testing

import CmuxSettings
import CmuxWorkspaces

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Covers the one decision that separates the two group header styles, so the
/// AppKit table configuration and the SwiftUI row snapshot cannot drift apart.
@Suite("Sidebar workspace group header projection")
struct SidebarWorkspaceGroupHeaderProjectionTests {
    private let groupID = UUID()
    private let anchorID = UUID()
    private let secondID = UUID()
    private let thirdID = UUID()

    private var members: [UUID] { [anchorID, secondID, thirdID] }

    private func makeGroup(
        isCollapsed: Bool = false,
        isPinned: Bool = false,
        anchor: WorkspaceGroupAnchor? = nil
    ) -> WorkspaceGroup {
        WorkspaceGroup(
            id: groupID,
            name: "Demo",
            isCollapsed: isCollapsed,
            isPinned: isPinned,
            anchor: anchor ?? .workspace(anchorID),
            customColor: nil,
            iconSymbol: nil
        )
    }

    private func makeProjection(
        style: WorkspaceGroupHeaderStyle,
        group: WorkspaceGroup? = nil,
        memberWorkspaceIds: [UUID]? = nil,
        selectedWorkspaceId: UUID? = nil,
        selectedWorkspaceIds: Set<UUID> = []
    ) -> SidebarWorkspaceGroupHeaderProjection {
        SidebarWorkspaceGroupHeaderProjection(
            group: group ?? makeGroup(),
            headerStyle: style,
            memberWorkspaceIds: memberWorkspaceIds ?? members,
            selectedWorkspaceId: selectedWorkspaceId,
            selectedWorkspaceIds: selectedWorkspaceIds
        )
    }

    // MARK: - Anchor style keeps the shipped behavior

    @Test func anchorStyleUsesTheAnchorAsDragIdentity() {
        let projection = makeProjection(style: .anchor)
        #expect(projection.dragIdentity == anchorID)
        #expect(projection.rendersAsContainer == false)
    }

    @Test func anchorStyleFallsBackToTheGroupIdWhenEmpty() {
        let projection = makeProjection(
            style: .anchor,
            group: makeGroup(anchor: .empty(groupID)),
            memberWorkspaceIds: []
        )
        #expect(projection.dragIdentity == groupID)
    }

    @Test func anchorStylePaintsActiveWhenItsAnchorIsSelected() {
        let active = makeProjection(style: .anchor, selectedWorkspaceId: anchorID)
        #expect(active.isAnchorActive)

        let inactive = makeProjection(style: .anchor, selectedWorkspaceId: secondID)
        #expect(inactive.isAnchorActive == false)
    }

    @Test func anchorStyleIsMultiSelectedOnlyBeyondASingleRow() {
        let single = makeProjection(
            style: .anchor,
            selectedWorkspaceIds: [anchorID]
        )
        #expect(single.isMultiSelected == false)

        let multiple = makeProjection(
            style: .anchor,
            selectedWorkspaceIds: [anchorID, secondID]
        )
        #expect(multiple.isMultiSelected)
    }

    @Test func anchorStyleBadgeCountsTheAnchorWhileExpanded() {
        let projection = makeProjection(style: .anchor)
        #expect(projection.badgeWorkspaceIds == [anchorID])
    }

    @Test func anchorStyleBadgeCountsEveryMemberWhileCollapsed() {
        let projection = makeProjection(
            style: .anchor,
            group: makeGroup(isCollapsed: true)
        )
        #expect(projection.badgeWorkspaceIds == members)
    }

    @Test func anchorStyleMarkAllExcludesTheAnchor() {
        let projection = makeProjection(style: .anchor)
        #expect(projection.groupReadTargetIds == [anchorID])
        #expect(projection.markAllWorkspaceIds == [secondID, thirdID])
    }

    // MARK: - Container style

    @Test func containerStyleAlwaysUsesTheGroupIdAsDragIdentity() {
        let live = makeProjection(style: .container)
        #expect(live.dragIdentity == groupID)
        #expect(live.rendersAsContainer)

        let empty = makeProjection(
            style: .container,
            group: makeGroup(anchor: .empty(groupID)),
            memberWorkspaceIds: []
        )
        #expect(empty.dragIdentity == groupID)
    }

    /// The header owns no workspace, so it must never borrow a member's
    /// selection paint — that is what made the folder look like a session.
    @Test func containerStyleNeverPaintsAsASelectedSession() {
        let projection = makeProjection(
            style: .container,
            selectedWorkspaceId: anchorID,
            selectedWorkspaceIds: [anchorID, secondID]
        )
        #expect(projection.isAnchorActive == false)
        #expect(projection.isMultiSelected == false)
    }

    @Test func containerStyleBadgeCountsEveryMemberRegardlessOfCollapse() {
        let expanded = makeProjection(style: .container)
        #expect(expanded.badgeWorkspaceIds == members)

        let collapsed = makeProjection(
            style: .container,
            group: makeGroup(isCollapsed: true)
        )
        #expect(collapsed.badgeWorkspaceIds == members)
    }

    @Test func containerStyleReadActionsAddressTheWholeMembership() {
        let projection = makeProjection(style: .container)
        #expect(projection.groupReadTargetIds == members)
        #expect(projection.markAllWorkspaceIds == members)
        #expect(projection.latestNotificationWorkspaceIds == members)
    }

    /// Both read commands resolve to the same set, so a menu offering both
    /// would repeat one command; the menus hide the "mark all" pair on this.
    @Test func containerStyleReportsDuplicateReadActions() {
        let container = makeProjection(style: .container)
        #expect(container.groupReadActionsDuplicateMarkAll)
        #expect(container.groupReadTargetIds == container.markAllWorkspaceIds)

        let anchor = makeProjection(style: .anchor)
        #expect(anchor.groupReadActionsDuplicateMarkAll == false)
        #expect(anchor.groupReadTargetIds != anchor.markAllWorkspaceIds)
    }

    /// A single-member group is the case that shows the styles apart most
    /// plainly: anchor style leaves nothing to mark, container style marks it.
    @Test func singleMemberGroupDiffersBetweenStyles() {
        let anchorOnly = [anchorID]
        let anchorStyle = makeProjection(
            style: .anchor,
            memberWorkspaceIds: anchorOnly
        )
        #expect(anchorStyle.markAllWorkspaceIds.isEmpty)

        let containerStyle = makeProjection(
            style: .container,
            memberWorkspaceIds: anchorOnly
        )
        #expect(containerStyle.markAllWorkspaceIds == anchorOnly)
    }

    // MARK: - Style parsing

    @Test func headerStyleParsesItsConfigSpellings() {
        #expect(WorkspaceGroupHeaderStyle(rawString: "container") == .container)
        #expect(WorkspaceGroupHeaderStyle(rawString: "folder") == .container)
        #expect(WorkspaceGroupHeaderStyle(rawString: " Container ") == .container)
        #expect(WorkspaceGroupHeaderStyle(rawString: "anchor") == .anchor)
        #expect(WorkspaceGroupHeaderStyle(rawString: "session") == .anchor)
        #expect(WorkspaceGroupHeaderStyle(rawString: "sideways") == nil)
        #expect(WorkspaceGroupHeaderStyle(rawString: "") == nil)
        #expect(WorkspaceGroupHeaderStyle(rawString: nil) == nil)
    }

    @Test func headerStyleRoundTripsThroughUserDefaults() {
        for style in WorkspaceGroupHeaderStyle.allCases {
            let encoded = style.encodeForUserDefaults()
            #expect(WorkspaceGroupHeaderStyle.decodeFromUserDefaults(encoded) == style)
            #expect(WorkspaceGroupHeaderStyle.decodeFromJSON(style.encodeForJSON()) == style)
        }
    }
}
