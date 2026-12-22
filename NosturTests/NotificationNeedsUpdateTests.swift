//
//  NotificationNeedsUpdateTests.swift
//  NosturTests
//

import Testing
@testable import Nostur

struct NotificationNeedsUpdateTests {
    @Test func swipesFollowTheNotificationStripWithoutWrapping() {
        var page = NotificationPage(storedTab: "Posts")
        #expect(page == .mentions)
        #expect(page.adjacent(-1) == nil)
        for name in ["New Posts", "Reactions", "Reposts", "Zaps", "Followers"] {
            let next = page.adjacent(1)
            #expect(next?.rawValue == name)
            #expect(next?.adjacent(-1) == page)
            page = NotificationPage(storedTab: name)
        }
        #expect(page.adjacent(1) == nil)
        #expect(page.adjacent(-2) == nil)
    }


    @Test func unrelatedKind1DoesNotClearPendingReactionUpdate() {
        let afterReaction = NotificationsViewModel.mergeNeedsUpdate(
            current: true,
            eventIsNotification: false
        )

        #expect(afterReaction.needsUpdate)
        #expect(!afterReaction.shouldCheckNow)
    }

    @Test func firstRelevantReactionArmsImmediateCheck() {
        let firstReaction = NotificationsViewModel.mergeNeedsUpdate(
            current: false,
            eventIsNotification: true
        )

        #expect(firstReaction.needsUpdate)
        #expect(firstReaction.shouldCheckNow)
    }

    @Test func laterRelevantEventsWaitForTheTimer() {
        let laterReaction = NotificationsViewModel.mergeNeedsUpdate(
            current: true,
            eventIsNotification: true
        )

        #expect(laterReaction.needsUpdate)
        #expect(!laterReaction.shouldCheckNow)
    }

    @Test func unrelatedEventsLeaveTheFlagOff() {
        let unrelated = NotificationsViewModel.mergeNeedsUpdate(
            current: false,
            eventIsNotification: false
        )

        #expect(!unrelated.needsUpdate)
        #expect(!unrelated.shouldCheckNow)
    }
}

extension NotificationNeedsUpdateTests {
    @Test(arguments: ["Mentions", "Reactions", "Reposts", "Zaps", "Followers", "New Posts"])
    func onlyVisibleNotificationsInTheActiveWindowCanBeRead(tab: String) {
        func target(active: Bool = true, key: Bool = true, visible: Bool = true) -> NotificationReadTarget? {
            NotificationReadTarget.resolve(active: active, keyWindow: key, visible: visible,
                                           pubkey: "alice", tab: tab, needsRead: true, relayUnread: 0)
        }

        #expect(target(active: false) == nil)
        #expect(target(key: false) == nil)
        #expect(target(visible: false) == nil)
        #expect(target()?.tab == tab)
    }

    @MainActor @Test func switchingTabsOnlySelectsTheMatchingUnreadCount() {
        let model = NotificationsViewModel()
        model.unreadReactions_ = 1
        #expect(model.needsRead(forTab: "Reactions"))
        #expect(!model.needsRead(forTab: "Mentions"))
        model.unreadMentions_ = 1
        #expect(model.needsRead(forTab: "Mentions"))
        #expect(!model.needsRead(forTab: "Unknown"))
    }
}
