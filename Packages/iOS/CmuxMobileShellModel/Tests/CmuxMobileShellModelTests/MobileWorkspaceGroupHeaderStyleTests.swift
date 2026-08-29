import Foundation
import Testing

@testable import CmuxMobileShellModel

/// The phone mirrors its Mac's `workspaceGroups.headerStyle`. These cover the
/// wire parse and the one derivation difference it produces in the list.
@Suite struct MobileWorkspaceGroupHeaderStyleTests {
    private func workspace(
        _ id: String,
        group: String? = nil,
        unread: Bool = false,
        unreadCount: Int? = nil
    ) -> MobileWorkspacePreview {
        MobileWorkspacePreview(
            id: .init(rawValue: id),
            name: id,
            groupID: group.map { .init(rawValue: $0) },
            hasUnread: unread,
            unreadCount: unreadCount,
            terminals: []
        )
    }

    private func group(
        _ id: String,
        anchor: String? = nil,
        collapsed: Bool = false
    ) -> MobileWorkspaceGroupPreview {
        MobileWorkspaceGroupPreview(
            id: .init(rawValue: id),
            name: id,
            isCollapsed: collapsed,
            isPinned: false,
            anchorWorkspaceID: anchor.map { .init(rawValue: $0) },
            isEmpty: false
        )
    }

    // MARK: - Wire parse

    @Test func wireValueParsesBothStylesAndTheirSynonyms() {
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "container") == .container)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "folder") == .container)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: " Container ") == .container)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "anchor") == .anchor)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "session") == .anchor)
    }

    /// A host that predates the setting sends nothing. That must resolve to the
    /// projection the phone already had, never to a decode failure.
    @Test func absentOrUnknownWireValueFallsBackToAnchor() {
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: nil) == .anchor)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "") == .anchor)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "   ") == .anchor)
        #expect(MobileWorkspaceGroupHeaderStyle(wireValue: "sideways") == .anchor)
        #expect(MobileWorkspaceGroupHeaderStyle.legacyDefault == .anchor)
    }

    // MARK: - List derivation

    @Test func anchorStyleGivesTheAnchorNoRowOfItsOwn() {
        let items = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .anchor
        )
        let workspaceIDs = items.compactMap { item -> String? in
            guard case .workspace(let workspace, _) = item else { return nil }
            return workspace.id.rawValue
        }
        #expect(workspaceIDs == ["b"])
    }

    @Test func containerStyleKeepsTheAnchorAsAMemberRow() {
        let items = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .container
        )
        let workspaceIDs = items.compactMap { item -> String? in
            guard case .workspace(let workspace, _) = item else { return nil }
            return workspace.id.rawValue
        }
        #expect(workspaceIDs == ["a", "b"])
    }

    @Test func containerStyleIndentsTheAnchorLikeEveryOtherMember() {
        let items = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .container
        )
        let indents = items.compactMap { item -> Bool? in
            guard case .workspace(_, let indented) = item else { return nil }
            return indented
        }
        #expect(indents == [true, true])
    }

    @Test func bothStylesEmitExactlyOneHeaderPerGroup() {
        for style in MobileWorkspaceGroupHeaderStyle.allCases {
            let items = MobileWorkspaceListItem.items(
                workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
                groups: [group("g", anchor: "a")],
                headerStyle: style
            )
            let headers = items.filter { if case .groupHeader = $0 { return true } else { return false } }
            #expect(headers.count == 1, "one header expected for \(style)")
        }
    }

    /// The anchor header shows only its anchor's unread while expanded, because
    /// the other members carry their own. A container header owns no workspace,
    /// so it stands for the whole group in both collapse states.
    @Test func containerHeaderBadgeAggregatesWhileExpanded() {
        let workspaces = [
            workspace("a", group: "g"),
            workspace("b", group: "g", unread: true, unreadCount: 3),
        ]
        let groups = [group("g", anchor: "a")]

        let anchorItems = MobileWorkspaceListItem.items(
            workspaces: workspaces, groups: groups, headerStyle: .anchor
        )
        let containerItems = MobileWorkspaceListItem.items(
            workspaces: workspaces, groups: groups, headerStyle: .container
        )

        func headerUnread(_ items: [MobileWorkspaceListItem]) -> MobileWorkspaceUnreadState? {
            for item in items {
                if case .groupHeader(_, let unread) = item { return unread }
            }
            return nil
        }

        #expect(headerUnread(anchorItems) == .read)
        #expect(headerUnread(containerItems) != .read)
    }

    @Test func collapsedGroupHidesMembersInBothStyles() {
        for style in MobileWorkspaceGroupHeaderStyle.allCases {
            let items = MobileWorkspaceListItem.items(
                workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
                groups: [group("g", anchor: "a", collapsed: true)],
                headerStyle: style
            )
            let workspaceRows = items.filter {
                if case .workspace = $0 { return true } else { return false }
            }
            #expect(workspaceRows.isEmpty, "collapsed group should hide members for \(style)")
        }
    }

    /// A single-member group is where the two styles differ most visibly: the
    /// anchor projection renders a header alone, the container projection
    /// renders a header plus its one member.
    @Test func singleMemberGroupRendersOneRowOrTwo() {
        let anchorItems = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .anchor
        )
        #expect(anchorItems.count == 1)

        let containerItems = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .container
        )
        let rows = containerItems.filter {
            switch $0 {
            case .groupHeader, .workspace: return true
            default: return false
            }
        }
        #expect(rows.count == 2)
    }

    @Test func defaultParameterKeepsTheShippedAnchorProjection() {
        let explicit = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
            groups: [group("g", anchor: "a")],
            headerStyle: .anchor
        )
        let defaulted = MobileWorkspaceListItem.items(
            workspaces: [workspace("a", group: "g"), workspace("b", group: "g")],
            groups: [group("g", anchor: "a")]
        )
        #expect(explicit == defaulted)
    }
}
