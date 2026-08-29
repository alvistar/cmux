import AppKit
import CmuxFoundation
import CmuxNotifications
import SwiftUI
import CmuxSettings
import CmuxWorkspaces

extension VerticalTabsSidebar {
    func sidebarWorkspaceGroupTableConfiguration(
        group: WorkspaceGroup,
        memberWorkspaceIds: [UUID],
        renderContext: WorkspaceListRenderContext
    ) -> SidebarWorkspaceTableRowConfiguration {
        let settings = renderContext.tabItemSettings
        let anchorId = group.anchorWorkspaceId
        let liveAnchorId = group.liveAnchorWorkspaceId
        // Empty groups use their durable group id as the native drag identity;
        // live groups use the workspace anchor. Keep the visual source state
        // keyed to the same identity the drag monitor publishes. A container
        // header owns no workspace and uses the group id in every state.
        let header = SidebarWorkspaceGroupHeaderProjection(
            group: group,
            headerStyle: settings.workspaceGroupHeaderStyle,
            memberWorkspaceIds: memberWorkspaceIds,
            selectedWorkspaceId: tabManager.selectedTabId,
            selectedWorkspaceIds: selectedTabIds
        )
        let dragIdentity = header.dragIdentity
        let isAnchorActive = header.isAnchorActive
        let isMultiSelected = header.isMultiSelected
        let anchorCwd = liveAnchorId.flatMap { renderContext.workspaceById[$0]?.currentDirectory }
        let resolvedConfig = cmuxConfigStore.resolveWorkspaceGroupConfig(forCwd: anchorCwd)
        let effectiveColor = group.customColor ?? resolvedConfig?.color
        let effectiveIcon = RenderableSystemSymbol.resolvedWorkspaceGroupIcon(
            explicit: group.iconSymbol,
            configured: resolvedConfig?.iconSymbol
        )
        let multiSelectionBackgroundStyle = sidebarWorkspaceRowBackgroundStyle(
            activeTabIndicatorStyle: settings.activeTabIndicatorStyle,
            isActive: false,
            isMultiSelected: true,
            customColorHex: effectiveColor,
            colorScheme: renderContext.environment.colorScheme,
            sidebarSelectionColorHex: settings.selectionColorHex
        )
        let cwdContextMenuItems = resolvedConfig?.contextMenuItems ?? []
        let newWorkspacePlacement = resolvedConfig?.newWorkspacePlacement
        // The AppKit controller applies the current unread snapshot after row
        // construction, keeping this root projection outside Observation.
        let unreadSnapshot = SidebarUnreadSnapshot()
        let anchorUnreadCount = header.badgeWorkspaceIds.reduce(0) { partial, workspaceId in
            partial + unreadSnapshot.unreadCount(forWorkspaceId: workspaceId)
        }
        let canMarkAnchorRead = unreadSnapshot.canMarkWorkspaceRead(
            forWorkspaceIds: header.groupReadTargetIds
        )
        let canMarkAnchorUnread = unreadSnapshot.canMarkWorkspaceUnread(
            forWorkspaceIds: header.groupReadTargetIds
        )
        let anchorHasLatestNotification = header.latestNotificationWorkspaceIds.contains {
            unreadSnapshot.summary(forWorkspaceId: $0).hasLatestNotification
        }
        let canMarkAllRead = unreadSnapshot.canMarkWorkspaceRead(
            forWorkspaceIds: header.markAllWorkspaceIds
        )
        let canMarkAllUnread = unreadSnapshot.canMarkWorkspaceUnread(
            forWorkspaceIds: header.markAllWorkspaceIds
        )
        let topDropIndicatorVisible = SidebarTabDropIndicatorPredicate().topVisible(
            forTabId: anchorId,
            draggedTabId: dragState.draggedTabId,
            dropIndicator: dragState.dropIndicator,
            tabIds: renderContext.sidebarReorderIds
        )
        let bottomDropIndicatorVisible = SidebarTabDropIndicatorPredicate().bottomVisible(
            forTabId: anchorId,
            draggedTabId: dragState.draggedTabId,
            dropIndicator: dragState.dropIndicator,
            tabIds: renderContext.sidebarReorderIds,
            indicatorScope: dragState.dropIndicatorScope
        )
        let model = SidebarGroupHeaderRowModel(
            groupId: group.id,
            anchorWorkspaceId: group.anchorWorkspaceId,
            name: group.name,
            iconSymbol: effectiveIcon,
            tintHex: effectiveColor,
            isCollapsed: group.isCollapsed,
            isPinned: group.isPinned,
            isAnchorActive: isAnchorActive,
            rendersAsContainer: header.rendersAsContainer,
            isMultiSelected: isMultiSelected,
            multiSelectionBackgroundStyle: multiSelectionBackgroundStyle,
            memberCount: memberWorkspaceIds.count,
            anchorUnreadCount: anchorUnreadCount,
            canMarkRead: canMarkAnchorRead,
            canMarkUnread: canMarkAnchorUnread,
            hasLatestNotifications: anchorHasLatestNotification,
            canMarkAllRead: canMarkAllRead,
            canMarkAllUnread: canMarkAllUnread,
            shortcutHintText: nil,
            shortcutHintXOffset: settings.sidebarShortcutHintXOffset,
            shortcutHintYOffset: settings.sidebarShortcutHintYOffset,
            fontScale: settings.sidebarFontScale,
            globalFontMagnificationPercent: renderContext.environment.globalFontMagnificationPercent,
            cwdContextMenuItems: cwdContextMenuItems,
            rowSpacing: tabRowSpacing,
            isFirstRow: renderContext.sidebarReorderIds.first == anchorId,
            isBeingDragged: dragState.draggedTabId == dragIdentity,
            topDropIndicatorVisible: topDropIndicatorVisible,
            bottomDropIndicatorVisible: bottomDropIndicatorVisible,
            colorSchemeIsDark: renderContext.environment.colorScheme == .dark
        )
        let actions = SidebarGroupHeaderRowActions(
            onToggleCollapsed: { [weak tabManager, groupId = group.id] in
                tabManager?.toggleWorkspaceGroupCollapsed(groupId: groupId)
            },
            onFocusAnchor: {
                [weak tabManager, anchorId, groupId = group.id,
                 rendersAsContainer = header.rendersAsContainer,
                 selectedTabIds = $selectedTabIds,
                 lastSidebarSelectionIndex = $lastSidebarSelectionIndex] modifiers in
                guard let tabManager else { return }
                // A container header owns no workspace, so a click toggles the
                // group rather than focusing a session.
                if rendersAsContainer {
                    tabManager.toggleWorkspaceGroupCollapsed(groupId: groupId)
                    return
                }
                guard let anchorTab = tabManager.tabs.first(where: { $0.id == anchorId }) else { return }
                if modifiers.contains(.command) || modifiers.contains(.shift) {
                    let anchorIds = Set(tabManager.workspaceGroups.compactMap(\.liveAnchorWorkspaceId))
                    let toggledSelection = SidebarSelectionKindPolicy().anchorCmdClickSelection(
                        current: selectedTabIds.wrappedValue,
                        clickedAnchorId: anchorId,
                        anchorIds: anchorIds
                    )
                    selectedTabIds.wrappedValue = toggledSelection
                    tabManager.selectWorkspace(anchorTab)
                } else {
                    tabManager.selectWorkspace(anchorTab)
                    if selectedTabIds.wrappedValue != [anchorId] {
                        selectedTabIds.wrappedValue = [anchorId]
                    }
                }
                if let anchorIndex = tabManager.tabs.firstIndex(where: { $0.id == anchorId }) {
                    lastSidebarSelectionIndex.wrappedValue = anchorIndex
                }
            },
            onTapPlus: { [weak tabManager, groupId = group.id, placement = newWorkspacePlacement] in
                guard let tabManager else { return }
                let resolved = placement
                    ?? UserDefaultsSettingsClient(defaults: .standard).value(for: SettingCatalog().workspaceGroups.newWorkspacePlacement)
                _ = tabManager.createWorkspaceInGroup(groupId: groupId, placement: resolved)
            },
            onRunResolvedItem: { [weak tabManager, groupId = group.id] item in
                guard let tabManager else { return }
                SidebarWorkspaceGroupContextMenuRunner.run(
                    item: item,
                    tabManager: tabManager,
                    groupId: groupId
                )
            },
            onRename: { [weak tabManager, groupId = group.id, currentName = group.name] in
                guard let tabManager else { return }
                presentSidebarWorkspaceGroupRenamePrompt(
                    tabManager: tabManager,
                    groupId: groupId,
                    currentName: currentName
                )
            },
            onTogglePinned: { [weak tabManager, groupId = group.id] in
                tabManager?.toggleWorkspaceGroupPinned(groupId: groupId)
            },
            onMarkRead: { [weak notificationStore, liveAnchorId] in
                guard let liveAnchorId else { return }
                notificationStore?.markRead(forTabId: liveAnchorId)
            },
            onMarkUnread: { [weak notificationStore, liveAnchorId] in
                guard let liveAnchorId else { return }
                notificationStore?.markUnread(forTabId: liveAnchorId)
            },
            onClearLatestNotifications: { [weak notificationStore, liveAnchorId] in
                guard let liveAnchorId else { return }
                notificationStore?.clearLatestNotification(forTabId: liveAnchorId)
            },
            onMarkAllRead: { [weak tabManager, weak notificationStore, groupId = group.id, liveAnchorId] in
                guard let tabManager, let notificationStore else { return }
                // Resolve members live at action time: closures are excluded
                // from model equality, so a captured ID list could go stale
                // across a same-count membership swap.
                let ids = tabManager.tabs.compactMap { tab in
                    tab.groupId == groupId && tab.id != liveAnchorId ? tab.id : nil
                }
                // Only touch members that are actually unread, so we never run
                // notification teardown on already-read workspaces.
                for id in ids where notificationStore.canMarkWorkspaceRead(forTabIds: [id]) {
                    notificationStore.markRead(forTabId: id)
                }
            },
            onMarkAllUnread: { [weak tabManager, weak notificationStore, groupId = group.id, liveAnchorId] in
                guard let tabManager, let notificationStore else { return }
                let ids = tabManager.tabs.compactMap { tab in
                    tab.groupId == groupId && tab.id != liveAnchorId ? tab.id : nil
                }
                // Only mark members that are not already unread. Calling
                // markUnread on an already-unread member would set its manual
                // unread flag, which a later notification dismissal cannot
                // clear, leaving the workspace stuck unread.
                for id in ids where notificationStore.canMarkWorkspaceUnread(forTabIds: [id]) {
                    notificationStore.markUnread(forTabId: id)
                }
            },
            onUngroup: { [weak tabManager, groupId = group.id] in
                tabManager?.ungroupWorkspaceGroup(groupId: groupId)
            },
            onDelete: { [weak tabManager, groupId = group.id] in
                guard let tabManager,
                      let confirmation = tabManager.workspaceGrouping.deletionConfirmation(
                        groupId: groupId,
                        fallbackGroupName: group.name,
                        fallbackAnchorWorkspaceId: group.anchorWorkspaceId
                      ) else { return }
                if group.isPinned || confirmation.containedWorkspaceCount > 0 {
                    guard confirmDeleteWorkspaceGroup(
                        groupName: confirmation.groupName,
                        memberCount: confirmation.containedWorkspaceCount
                    ) else { return }
                }
                tabManager.workspaceGrouping.deleteWorkspaceGroup(confirmed: confirmation)
            },
            onEditConfig: {
                SidebarWorkspaceGroupConfigOpener.openCmuxConfigInEditor()
            },
            onOpenDocs: {
                SidebarWorkspaceGroupConfigOpener.openWorkspaceGroupsDocs()
            }
        )
        return SidebarWorkspaceTableRowConfiguration(
            groupHeaderModel: model,
            actions: actions,
            environment: renderContext.environment,
            unreadDependencyWorkspaceIds: Set(memberWorkspaceIds)
                .union(liveAnchorId.map { [$0] } ?? []),
            unreadRebuild: {
                [model,
                 badgeWorkspaceIds = header.badgeWorkspaceIds,
                 groupReadTargetIds = header.groupReadTargetIds,
                 markAllWorkspaceIds = header.markAllWorkspaceIds,
                 latestNotificationWorkspaceIds = header.latestNotificationWorkspaceIds] snapshot in
                // Membership, collapse, and header style are structural row
                // inputs, so their changes rebuild this configuration. The
                // projection's id lists already encode the style, so an unread
                // refresh never re-derives anchor-versus-container semantics.
                var fresh = model
                fresh.anchorUnreadCount = badgeWorkspaceIds.reduce(0) {
                    $0 + snapshot.unreadCount(forWorkspaceId: $1)
                }
                fresh.canMarkRead = snapshot.canMarkWorkspaceRead(
                    forWorkspaceIds: groupReadTargetIds
                )
                fresh.canMarkUnread = snapshot.canMarkWorkspaceUnread(
                    forWorkspaceIds: groupReadTargetIds
                )
                fresh.hasLatestNotifications = latestNotificationWorkspaceIds.contains {
                    snapshot.summary(forWorkspaceId: $0).hasLatestNotification
                }
                fresh.canMarkAllRead = snapshot.canMarkWorkspaceRead(
                    forWorkspaceIds: markAllWorkspaceIds
                )
                fresh.canMarkAllUnread = snapshot.canMarkWorkspaceUnread(
                    forWorkspaceIds: markAllWorkspaceIds
                )
                return fresh
            }
        )
    }

    func sidebarWorkspaceGroupRowSnapshot(
        group: WorkspaceGroup,
        memberWorkspaceIds: [UUID],
        renderContext: WorkspaceListRenderContext,
        unreadSnapshot: SidebarUnreadSnapshot,
        notificationIndex: SidebarWorkspaceNotificationIndex,
        shouldCollectWorkspaceDropTargets: Bool
    ) -> SidebarWorkspaceGroupRowSnapshot {
        let unreadSummariesByWorkspaceId = unreadSnapshot.summaryByWorkspaceId
        let settings = renderContext.tabItemSettings
        let anchorId = group.anchorWorkspaceId
        let liveAnchorId = group.liveAnchorWorkspaceId
        let header = SidebarWorkspaceGroupHeaderProjection(
            group: group,
            headerStyle: settings.workspaceGroupHeaderStyle,
            memberWorkspaceIds: memberWorkspaceIds,
            selectedWorkspaceId: tabManager.selectedTabId,
            selectedWorkspaceIds: selectedTabIds
        )
        let dragIdentity = header.dragIdentity
        let isAnchorActive = header.isAnchorActive
        let isMultiSelected = header.isMultiSelected
        let anchorCwd = liveAnchorId.flatMap { renderContext.workspaceById[$0]?.currentDirectory }
        let resolvedConfig = cmuxConfigStore.resolveWorkspaceGroupConfig(forCwd: anchorCwd)
        let effectiveColor = group.customColor ?? resolvedConfig?.color
        let effectiveIcon = RenderableSystemSymbol.resolvedWorkspaceGroupIcon(
            explicit: group.iconSymbol,
            configured: resolvedConfig?.iconSymbol
        )
        let multiSelectionBackgroundStyle = sidebarWorkspaceRowBackgroundStyle(
            activeTabIndicatorStyle: settings.activeTabIndicatorStyle,
            isActive: false,
            isMultiSelected: true,
            customColorHex: effectiveColor,
            colorScheme: renderContext.environment.colorScheme,
            sidebarSelectionColorHex: settings.selectionColorHex
        )
        let cwdContextMenuItems = resolvedConfig?.contextMenuItems ?? []
        let newWorkspacePlacement = resolvedConfig?.newWorkspacePlacement
        let anchorUnreadCount = header.badgeWorkspaceIds.reduce(0) { partial, workspaceId in
            partial + (unreadSummariesByWorkspaceId[workspaceId]?.unreadCount ?? 0)
        }
        let canMarkAnchorRead = unreadSnapshot.canMarkWorkspaceRead(
            forWorkspaceIds: header.groupReadTargetIds
        )
        let canMarkAnchorUnread = unreadSnapshot.canMarkWorkspaceUnread(
            forWorkspaceIds: header.groupReadTargetIds
        )
        let anchorHasLatestNotification = header.latestNotificationWorkspaceIds.contains {
            notificationIndex.hasNotification(workspaceId: $0)
        }
        let canMarkAllRead = unreadSnapshot.canMarkWorkspaceRead(
            forWorkspaceIds: header.markAllWorkspaceIds
        )
        let canMarkAllUnread = unreadSnapshot.canMarkWorkspaceUnread(
            forWorkspaceIds: header.markAllWorkspaceIds
        )
        let rowId = SidebarWorkspaceRenderItemID.group(group.id)
        let isPointerHovering = pointerInteractionMonitor.hoveredRowId == rowId
        let topDropIndicatorVisible = SidebarTabDropIndicatorPredicate().topVisible(
            forTabId: anchorId,
            draggedTabId: dragState.draggedTabId,
            dropIndicator: dragState.dropIndicator,
            tabIds: renderContext.sidebarReorderIds
        )
        let bottomDropIndicatorVisible = SidebarTabDropIndicatorPredicate().bottomVisible(
            forTabId: anchorId,
            draggedTabId: dragState.draggedTabId,
            dropIndicator: dragState.dropIndicator,
            tabIds: renderContext.sidebarReorderIds,
            indicatorScope: dragState.dropIndicatorScope
        )
        return SidebarWorkspaceGroupRowSnapshot(
            groupId: group.id,
            anchorWorkspaceId: header.dragIdentity,
            rendersAsContainer: header.rendersAsContainer,
            name: group.name,
            iconSymbol: effectiveIcon,
            tintHex: effectiveColor,
            isCollapsed: group.isCollapsed,
            isPinned: group.isPinned,
            isAnchorActive: isAnchorActive,
            isMultiSelected: isMultiSelected,
            multiSelectionBackgroundStyle: multiSelectionBackgroundStyle,
            memberCount: memberWorkspaceIds.count,
            anchorUnreadCount: anchorUnreadCount,
            canMarkRead: canMarkAnchorRead,
            canMarkUnread: canMarkAnchorUnread,
            hasLatestNotifications: anchorHasLatestNotification,
            canMarkAllRead: canMarkAllRead,
            canMarkAllUnread: canMarkAllUnread,
            shortcutDigit: nil,
            shortcutModifierSymbol: nil,
            showsShortcutHint: false,
            isPointerHovering: isPointerHovering,
            shortcutHintXOffset: settings.sidebarShortcutHintXOffset,
            shortcutHintYOffset: settings.sidebarShortcutHintYOffset,
            fontScale: settings.sidebarFontScale,
            cwdContextMenuItems: cwdContextMenuItems,
            newWorkspacePlacement: newWorkspacePlacement,
            rowSpacing: tabRowSpacing,
            isFirstRow: renderContext.sidebarReorderIds.first == anchorId,
            isBeingDragged: dragState.draggedTabId == dragIdentity,
            topDropIndicatorVisible: topDropIndicatorVisible,
            bottomDropIndicatorVisible: bottomDropIndicatorVisible,
            shouldCollectWorkspaceDropTargets: shouldCollectWorkspaceDropTargets
        )
    }

    /// Assembles one group row from immutable values when the lazy stack asks
    /// for it. Model references appear only inside user-invoked action
    /// closures; row realization performs no observable reads or mutations.
    func sidebarWorkspaceGroupRow(
        snapshot: SidebarWorkspaceGroupRowSnapshot
    ) -> SidebarWorkspaceGroupRowView {
        let rowId = SidebarWorkspaceRenderItemID.group(snapshot.groupId)
        let header = SidebarWorkspaceGroupHeaderView(
            groupId: snapshot.groupId,
            anchorWorkspaceId: snapshot.anchorWorkspaceId,
            name: snapshot.name,
            iconSymbol: snapshot.iconSymbol,
            tintHex: snapshot.tintHex,
            isCollapsed: snapshot.isCollapsed,
            isPinned: snapshot.isPinned,
            isAnchorActive: snapshot.isAnchorActive,
            isMultiSelected: snapshot.isMultiSelected,
            multiSelectionBackgroundStyle: snapshot.multiSelectionBackgroundStyle,
            memberCount: snapshot.memberCount,
            anchorUnreadCount: snapshot.anchorUnreadCount,
            canMarkRead: snapshot.canMarkRead,
            canMarkUnread: snapshot.canMarkUnread,
            hasLatestNotifications: snapshot.hasLatestNotifications,
            canMarkAllRead: snapshot.canMarkAllRead,
            canMarkAllUnread: snapshot.canMarkAllUnread,
            shortcutDigit: snapshot.shortcutDigit,
            shortcutModifierSymbol: snapshot.shortcutModifierSymbol,
            showsShortcutHint: snapshot.showsShortcutHint,
            isPointerHovering: snapshot.isPointerHovering,
            shortcutHintXOffset: snapshot.shortcutHintXOffset,
            shortcutHintYOffset: snapshot.shortcutHintYOffset,
            fontScale: snapshot.fontScale,
            cwdContextMenuItems: snapshot.cwdContextMenuItems,
            newWorkspacePlacement: snapshot.newWorkspacePlacement,
            rowSpacing: snapshot.rowSpacing,
            isFirstRow: snapshot.isFirstRow,
            isBeingDragged: snapshot.isBeingDragged,
            topDropIndicatorVisible: snapshot.topDropIndicatorVisible,
            bottomDropIndicatorVisible: snapshot.bottomDropIndicatorVisible,
            rendersAsContainer: snapshot.rendersAsContainer,
            onToggleCollapsed: { [weak tabManager, groupId = snapshot.groupId] in
                tabManager?.toggleWorkspaceGroupCollapsed(groupId: groupId)
            },
            onFocusAnchor: { [weak tabManager, anchorId = snapshot.anchorWorkspaceId, groupId = snapshot.groupId, rendersAsContainer = snapshot.rendersAsContainer, selectedTabIds = $selectedTabIds, lastSidebarSelectionIndex = $lastSidebarSelectionIndex] modifiers in
                guard let tabManager else { return }
                // A container header owns no workspace, so a click toggles the
                // group rather than focusing a session.
                if rendersAsContainer {
                    tabManager.toggleWorkspaceGroupCollapsed(groupId: groupId)
                    return
                }
                guard let anchorTab = tabManager.tabs.first(where: { $0.id == anchorId }) else { return }
                if modifiers.contains(.command) || modifiers.contains(.shift) {
                    let anchorIds = Set(tabManager.workspaceGroups.compactMap(\.liveAnchorWorkspaceId))
                    let toggledSelection = SidebarSelectionKindPolicy().anchorCmdClickSelection(
                        current: selectedTabIds.wrappedValue,
                        clickedAnchorId: anchorId,
                        anchorIds: anchorIds
                    )
                    selectedTabIds.wrappedValue = toggledSelection
                    tabManager.selectWorkspace(anchorTab)
                } else {
                    tabManager.selectWorkspace(anchorTab)
                    if selectedTabIds.wrappedValue != [anchorId] {
                        selectedTabIds.wrappedValue = [anchorId]
                    }
                }
                if let anchorIndex = tabManager.tabs.firstIndex(where: { $0.id == anchorId }) {
                    lastSidebarSelectionIndex.wrappedValue = anchorIndex
                }
            },
            onTapPlus: { [weak tabManager, groupId = snapshot.groupId, placement = snapshot.newWorkspacePlacement] in
                guard let tabManager else { return }
                let resolved = placement
                    ?? UserDefaultsSettingsClient(defaults: .standard).value(for: SettingCatalog().workspaceGroups.newWorkspacePlacement)
                _ = tabManager.createWorkspaceInGroup(groupId: groupId, placement: resolved)
            },
            onRunResolvedItem: { [weak tabManager, groupId = snapshot.groupId] item in
                guard let tabManager else { return }
                SidebarWorkspaceGroupContextMenuRunner.run(
                    item: item,
                    tabManager: tabManager,
                    groupId: groupId
                )
            },
            onRename: { [weak tabManager, groupId = snapshot.groupId, currentName = snapshot.name] in
                guard let tabManager else { return }
                presentSidebarWorkspaceGroupRenamePrompt(
                    tabManager: tabManager,
                    groupId: groupId,
                    currentName: currentName
                )
            },
            onTogglePinned: { [weak tabManager, groupId = snapshot.groupId] in
                tabManager?.toggleWorkspaceGroupPinned(groupId: groupId)
            },
            onMarkRead: { [weak notificationStore, anchorId = snapshot.anchorWorkspaceId, memberCount = snapshot.memberCount] in
                guard let notificationStore,
                      memberCount > 0,
                      notificationStore.canMarkWorkspaceRead(forTabIds: [anchorId]) else {
                    return
                }
                notificationStore.markRead(forTabId: anchorId)
            },
            onMarkUnread: { [weak notificationStore, anchorId = snapshot.anchorWorkspaceId, memberCount = snapshot.memberCount] in
                guard let notificationStore,
                      memberCount > 0,
                      notificationStore.canMarkWorkspaceUnread(forTabIds: [anchorId]) else {
                    return
                }
                notificationStore.markUnread(forTabId: anchorId)
            },
            onClearLatestNotifications: {
                [weak notificationStore, anchorId = snapshot.anchorWorkspaceId,
                 memberCount = snapshot.memberCount] in
                guard memberCount > 0 else { return }
                notificationStore?.clearLatestNotification(forTabId: anchorId)
            },
            onMarkAllRead: { [weak tabManager, weak notificationStore, groupId = snapshot.groupId, anchorId = snapshot.anchorWorkspaceId] in
                guard let tabManager, let notificationStore else { return }
                // Resolve members live at action time: the header is .equatable()
                // and closures are excluded from ==, so a captured ID list could
                // go stale across a same-count membership swap.
                let ids = tabManager.tabs.compactMap { $0.groupId == groupId && $0.id != anchorId ? $0.id : nil }
                // Only touch members that are actually unread, so we never run
                // notification teardown on already-read workspaces.
                for id in ids where notificationStore.canMarkWorkspaceRead(forTabIds: [id]) {
                    notificationStore.markRead(forTabId: id)
                }
            },
            onMarkAllUnread: { [weak tabManager, weak notificationStore, groupId = snapshot.groupId, anchorId = snapshot.anchorWorkspaceId] in
                guard let tabManager, let notificationStore else { return }
                let ids = tabManager.tabs.compactMap { $0.groupId == groupId && $0.id != anchorId ? $0.id : nil }
                // Only mark members that are not already unread. Calling
                // markUnread on an already-unread member would set its manual
                // unread flag, which a later notification dismissal cannot
                // clear, leaving the workspace stuck unread.
                for id in ids where notificationStore.canMarkWorkspaceUnread(forTabIds: [id]) {
                    notificationStore.markUnread(forTabId: id)
                }
            },
            onUngroup: { [weak tabManager, groupId = snapshot.groupId] in
                tabManager?.ungroupWorkspaceGroup(groupId: groupId)
            },
            onDelete: { [weak tabManager, groupId = snapshot.groupId, fallbackName = snapshot.name, fallbackAnchorId = snapshot.anchorWorkspaceId] in
                guard let tabManager,
                      let confirmation = tabManager.workspaceGrouping.deletionConfirmation(
                        groupId: groupId,
                        fallbackGroupName: fallbackName,
                        fallbackAnchorWorkspaceId: fallbackAnchorId
                      ) else { return }
                if snapshot.isPinned || confirmation.containedWorkspaceCount > 0 {
                    guard confirmDeleteWorkspaceGroup(
                        groupName: confirmation.groupName,
                        memberCount: confirmation.containedWorkspaceCount
                    ) else { return }
                }
                tabManager.workspaceGrouping.deleteWorkspaceGroup(confirmed: confirmation)
            },
            onEditConfig: {
                SidebarWorkspaceGroupConfigOpener.openCmuxConfigInEditor()
            },
            onOpenDocs: {
                SidebarWorkspaceGroupConfigOpener.openWorkspaceGroupsDocs()
            },
            onContextMenuAppear: {},
            onContextMenuDisappear: {}
        )

        return SidebarWorkspaceGroupRowView(
            header: header,
            groupId: snapshot.groupId,
            anchorWorkspaceId: snapshot.anchorWorkspaceId,
            shouldCollectWorkspaceDropTargets: snapshot.shouldCollectWorkspaceDropTargets,
            onPointerFrameChange: { [pointerInteractionMonitor, workspaceId = snapshot.memberCount == 0 ? snapshot.groupId : snapshot.anchorWorkspaceId] frame in
                pointerInteractionMonitor.updateFrame(frame, for: rowId, workspaceId: workspaceId)
            },
            onPointerFrameDisappear: { [pointerInteractionMonitor] in
                pointerInteractionMonitor.removeFrame(for: rowId)
            }
        )
    }
}
