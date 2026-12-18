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
        let layout = SpacePagerLayout(count: 3, selection: 1, leaving: nil)
        #expect((0 ..< 3).filter(layout.draws) == [1])
    }

    /// As the downloads over the first space: the page on the left slides
    /// over, the one under it steps back.
    @Test func stacksThePagesAsTheDownloads() {
        let layout = SpacePagerLayout(count: 3, selection: 1, leaving: nil)
        #expect(layout.placement(of: 1).opacity == 1 && layout.placement(of: 1).shadow == 0)
        #expect(layout.placement(of: 1).offset == 0 && layout.placement(of: 1).scale == 1)
        #expect((0 ..< 3).allSatisfy { layout.placement(of: $0).shadow == 0 })
        // See-through pages: the one under is hidden where the one on top is.
        #expect((0 ..< 3).map(layout.covered) == [0, 0, 1])
        #expect(layout.placement(of: 0).offset == -1)
        #expect(layout.placement(of: 2).scale == StackSlide.under(covered: 1).scale)
        #expect(layout.zIndex(of: 0) > layout.zIndex(of: 1) && layout.zIndex(of: 1) > layout.zIndex(of: 2))
        // The downloads' own move, half way.
        #expect(StackSlide.over(shown: 0.5).offset == -0.5)
        let half = StackSlide.under(covered: 0.5)
        #expect(abs(half.offset - 0.06) < 1e-9 && abs(half.scale - 0.97) < 1e-9 && abs(half.opacity - 0.75) < 1e-9)
        #expect(StackSlide.over(shown: 1) == .init(offset: 0, scale: 1, opacity: 1, shadow: 0.08))
    }

    /// The page left stays drawn while the move runs.
    @Test func drawsThePageLeftDuringAMove() {
        let layout = SpacePagerLayout(count: 4, selection: 3, leaving: 0)
        #expect((0 ..< 4).filter(layout.draws) == [0, 3])
    }

    /// The page left is known in the update that selects the next one (the
    /// one that carries the animation), not after: it slides instead of
    /// vanishing at once.
    @MainActor
    @Test func knowsThePageLeftAtOnce() {
        let memory = SpacePagerMemory()
        #expect(memory.note("a") == nil)
        #expect(memory.note("a") == nil)
        #expect(memory.note("b") == "a")
        // Computed again before the move ends: still drawn.
        #expect(memory.note("b") == "a")
        memory.release()
        #expect(memory.note("b") == nil)
        // Back before the end: the page left is the one shown just before.
        #expect(memory.note("c") == "b")
        #expect(memory.note("b") == "c")
        memory.reset()
        #expect(memory.note("a") == nil)
    }

    /// A space deleted, or none left: never a page out of range.
    @Test func keepsEverythingInRange() {
        #expect(SpacePagerLayout(count: 3, selection: 7, leaving: 5).index == 2)
        #expect(SpacePagerLayout(count: 3, selection: 7, leaving: 5).leaving == nil)
        #expect(SpacePagerLayout(count: 3, selection: -1, leaving: nil).index == 0)
        #expect(SpacePagerLayout(count: 0, selection: 2, leaving: 1).index == 0)
        #expect(SpacePagerLayout(count: 0, selection: 2, leaving: 1).leaving == nil)
        #expect(SpacePagerLayout(count: 2, selection: 1, leaving: 1).leaving == nil)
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
    /// between, both ways, instead of jumping (the page left vanished at once).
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

                #expect(try await places(moving: second, in: window, managers).count >= 3)
                try await Task.sleep(for: SpacePager<String, EmptyView>.leavingDuration)
                #expect(try await places(moving: first, in: window, managers).count >= 3)
            }
        }

        /// The places of the sidebar's lists (window x) seen during the move
        /// to `space`.
        private func places(
            moving space: TabContainer,
            in window: BrowserTestWindow,
            _ managers: TabManagerTestWindow
        ) async throws -> Set<Int> {
            withAnimation(StackSlide.animation) {
                managers.tabManager.activateContainer(space)
            }
            var seen: Set<Int> = []
            for _ in 0 ..< 30 {
                try await Task.sleep(for: .milliseconds(30))
                try seen.formUnion(listPlaces(in: #require(window.window.contentView)))
            }
            return seen
        }

        private func listPlaces(in view: NSView) -> [Int] {
            var places: [Int] = []
            if view is NSScrollView {
                let frame = view.convert(view.bounds, to: nil)
                if frame.minX < 400 { places.append(Int(frame.minX.rounded())) }
            }
            for subview in view.subviews {
                places += listPlaces(in: subview)
            }
            return places
        }
    }
}
