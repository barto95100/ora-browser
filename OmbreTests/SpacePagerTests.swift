import AppKit
import Combine
import Foundation
@testable import Ombre
import SwiftUI
import Testing

/// The spaces' pager in the sidebar (`SpacePager`): plain SwiftUI since
/// AppKit's page controller crashed three times (a transition with no page
/// in place, a new space shown at once, and the sidebar changing during its
/// own swipe tracking).
struct SpacePagerLayoutTests {
    @Test func drawsOnlyTheSelectedPage() {
        let layout = SpacePagerLayout(count: 3, selection: 1, leaving: [])
        #expect((0 ..< 3).filter(layout.draws) == [1])
    }

    /// A carousel: side by side, never on each other.
    @Test func placesThePagesSideBySide() {
        let layout = SpacePagerLayout(count: 4, selection: 1, leaving: [3])
        #expect((0 ..< 4).map(layout.offset) == [-1, 0, 1, 2])
        // The downloads' own move, half way.
        #expect(StackSlide.over(shown: 0.5).offset == -0.5)
        let half = StackSlide.under(covered: 0.5)
        #expect(abs(half.offset - 0.06) < 1e-9 && abs(half.scale - 0.97) < 1e-9 && abs(half.opacity - 0.75) < 1e-9)
        #expect(StackSlide.over(shown: 1) == .init(offset: 0, scale: 1, opacity: 1, shadow: 0.08))
    }

    /// The page selected is first drawn beside the one in place (so that it
    /// slides in, its lists made before the move), then moves in place and
    /// the other is left; quick moves keep each page left drawn.
    @MainActor
    @Test func drawsThePageSelectedBesideFirst() {
        let memory = SpacePagerMemory()
        #expect(memory.note("a") == .init(shown: "a"))
        // Selected: drawn beside, not moved yet; computed again, the same.
        #expect(memory.note("b") == .init(shown: "a", arriving: "b"))
        #expect(memory.note("b") == .init(shown: "a", arriving: "b"))
        memory.advance()
        #expect(memory.note("b") == .init(shown: "b", leaving: ["a"]))
        memory.release()
        #expect(memory.note("b") == .init(shown: "b"))
        // Back before the end of a move.
        _ = memory.note("c")
        memory.advance()
        #expect(memory.note("b") == .init(shown: "c", arriving: "b"))
        // The page in place deleted: the selected one is in place at once.
        #expect(memory.note("d", exists: { $0 != "c" }) == .init(shown: "d"))
        memory.reset()
        #expect(memory.note("a") == .init(shown: "a"))
        // Two moves in a row: both pages left stay drawn.
        _ = memory.note("b")
        memory.advance()
        _ = memory.note("c")
        memory.advance()
        #expect(memory.note("c") == .init(shown: "c", leaving: ["a", "b"]))
    }

    @Test func drawsThePageAboutToCome() {
        let layout = SpacePagerLayout(count: 4, selection: 1, leaving: [0], arriving: 3)
        #expect((0 ..< 4).filter(layout.draws) == [0, 1, 3])
        #expect(SpacePagerLayout(count: 2, selection: 1, leaving: [], arriving: 1).arriving == nil)
    }

    /// A space deleted, or none left: never a page out of range.
    @Test func keepsEverythingInRange() {
        #expect(SpacePagerLayout(count: 3, selection: 7, leaving: [5]).index == 2)
        #expect(SpacePagerLayout(count: 3, selection: 7, leaving: [5]).leaving.isEmpty)
        #expect(SpacePagerLayout(count: 3, selection: -1, leaving: []).index == 0)
        #expect(SpacePagerLayout(count: 0, selection: 2, leaving: [1]).index == 0)
        #expect(SpacePagerLayout(count: 0, selection: 2, leaving: [1]).leaving.isEmpty)
        #expect(SpacePagerLayout(count: 2, selection: 1, leaving: [1]).leaving.isEmpty)
    }
}

extension TabManagerTests {
    /// Closing a loaded pinned tab, then showing it again, stays in its
    /// space: the sidebar's pager has no reason to move.
    @MainActor
    struct PinnedReload {
        @Test func pinnedTabClosedThenShownStaysInItsSpace() async throws {
            try await TabManagerTestWindow.runTwo { window, _ in
                _ = window.createSpace("Before")
                let space = window.createSpace("Work")
                window.tabManager.activateContainer(space)
                let pinned = try await window.openLoaded("pinned")
                window.tabManager.togglePinTab(pinned)
                var spaces: [UUID?] = []
                let observation = window.tabManager.$activeContainer.sink { spaces.append($0?.id) }
                defer { observation.cancel() }

                await window.close(pinned)
                window.tabManager.activateTab(pinned)
                await window.waitUntil("loaded again") { pinned.isWebViewReady }
                await window.waitUntil("caught up") { window.tabManager.pendingSync == nil }

                #expect(spaces.allSatisfy { $0 == space.id }, "spaces shown: \(spaces)")
            }
        }
    }
}

extension TabManagerTests {
    /// The crash of 15/11: a tab closed while the sidebar moved to another
    /// space (a swipe). In a real browser window, the same change of space
    /// as a swipe (animated), with the tab closed in the middle of it, then
    /// a space deleted during the next move.
    @MainActor
    @Suite(.serialized)
    struct SpaceChangeDuringClose {
        @Test func closingATabDuringASpaceChange() async throws {
            try await TabManagerTestWindow.run { managers in
                let first = try managers.activeSpace
                let closing = try await managers.openLoaded("closing")
                let staying = try await managers.openLoaded("staying")
                let second = managers.createSpace("Second")
                managers.addUnloadedTab("/other", order: 0, in: second)
                let window = try await BrowserTestWindow.open(managers)
                defer { window.close() }
                await window.settle()

                withAnimation(StackSlide.animation) {
                    managers.tabManager.activateContainer(second)
                }
                await window.settle()
                managers.tabManager.closeTab(tab: closing)
                await window.settle()
                await managers.waitUntilClosed(closing)

                let third = managers.createSpace("Third")
                await window.settle()
                withAnimation(StackSlide.animation) {
                    managers.tabManager.activateContainer(first)
                }
                await window.settle()
                managers.modelContext.delete(third)
                try managers.modelContext.save()
                try await Task.sleep(for: SpacePager<String, EmptyView>.leavingDuration + .milliseconds(100))
                await window.settle()

                #expect(managers.tabManager.activeContainer?.id == first.id)
                #expect(first.tabs.contains { $0.id == staying.id })
                #expect(!first.tabs.contains { $0.id == closing.id })
                #expect(window.sidebarFrame != nil)
            }
        }
    }
}

extension TabManagerTests {
    /// In a real browser window, a change of space inside an animation (a
    /// click, a swipe) moves the pages: their lists go through the places in
    /// between, both ways, instead of jumping (the page left vanished at
    /// once), and side by side, never on each other.
    @MainActor
    @Suite(.serialized)
    struct SpaceChangeAnimates {
        @Test func theListsSlideBothWays() async throws {
            try await TabManagerTestWindow.run { managers in
                let first = try managers.activeSpace
                _ = try await managers.openLoaded("one")
                let second = managers.createSpace("Second")
                managers.addUnloadedTab("/other", order: 0, in: second)
                let window = try await BrowserTestWindow.open(managers)
                defer { window.close() }
                managers.tabManager.activateContainer(first)
                await window.settle()
                try await Task.sleep(for: SpacePager<String, EmptyView>.leavingDuration)
                await window.settle()

                let width = try #require(window.sidebarFrame).width
                for space in [second, first] {
                    let rest = try listPlaces(in: window)
                    // One list a page.
                    #expect(rest.count == 1)
                    let start = try #require(rest.first)
                    let seen = try await places(moving: space, in: window, managers)
                    // A place in between, not only the ends (a jump).
                    let ends = [start - Int(width), start, start + Int(width)]
                    #expect(seen.flatMap(\.self).contains { place in ends.allSatisfy { abs($0 - place) > 2 } })
                    #expect(seen.contains { $0.count == 2 })
                    // Two lists drawn: a whole page apart.
                    for pair in seen where pair.count == 2 {
                        #expect(abs(CGFloat(pair[0] - pair[1])) >= width - 2, "\(pair), width \(width)")
                    }
                    try await Task.sleep(for: SpacePager<String, EmptyView>.leavingDuration)
                }
                // Without an animation (a shortcut, a link opened in another
                // space), after animated ones: at once, no place in between.
                let rest = try listPlaces(in: window)
                let start = try #require(rest.first)
                let ends = [start - Int(width), start, start + Int(width)]
                let seen = try await places(moving: second, in: window, managers, animated: false)
                #expect(seen.allSatisfy { !$0.isEmpty })
                #expect(seen.first?.contains { abs($0 - start) <= 2 } == true)
                #expect(seen.flatMap(\.self).allSatisfy { place in ends.contains { abs($0 - place) <= 2 } })
            }
        }

        /// The places of the sidebar's lists (window x), at each moment of
        /// the move to `space`.
        private func places(
            moving space: TabContainer,
            in window: BrowserTestWindow,
            _ managers: TabManagerTestWindow,
            animated: Bool = true
        ) async throws -> [[Int]] {
            withAnimation(animated ? StackSlide.animation : nil) {
                managers.tabManager.activateContainer(space)
            }
            var seen: [[Int]] = []
            for _ in 0 ..< 30 {
                try await Task.sleep(for: .milliseconds(30))
                try seen.append(listPlaces(in: window))
            }
            return seen
        }

        /// The sidebar's lists (window x), from a page left to a page
        /// arriving (each a pager's width away), not the page's content.
        private func listPlaces(in window: BrowserTestWindow) throws -> [Int] {
            let pager = try #require(window.sidebarFrame)
            // A list sits a little inside its page.
            let range = (pager.minX - pager.width - 40) ... (pager.maxX + 40)
            return try scrollViews(in: #require(window.window.contentView))
                .map { $0.convert($0.bounds, to: nil).minX }
                .filter(range.contains)
                .map { Int($0.rounded()) }
        }

        private func scrollViews(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollViews)
        }
    }
}
