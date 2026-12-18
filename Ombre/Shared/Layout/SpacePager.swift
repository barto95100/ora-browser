import AppKit
import SwiftUI

/// Which pages the pager draws: the selected one, and the one it leaves while
/// the move to it runs. The others are empty frames: a space not shown costs
/// nothing.
struct SpacePagerLayout: Equatable {
    let count: Int
    let index: Int
    let leaving: Int?

    init(count: Int, selection: Int, leaving: Int?) {
        self.count = count
        let index = count == 0 ? 0 : min(max(selection, 0), count - 1)
        self.index = index
        self.leaving = leaving.flatMap { (0 ..< count).contains($0) && $0 != index ? $0 : nil }
    }

    func draws(_ page: Int) -> Bool {
        page == index || page == leaving
    }

    /// Pages are stacked, each one over those on its right, as the downloads
    /// over the first space: the pages before the selected one are slid out
    /// to the left, those after it sit under it, pushed back.
    /// Without the downloads' shadow: a page has no background of its own,
    /// each tab row would cast one.
    func placement(of page: Int) -> StackSlide.Placement {
        var placement = page < index ? StackSlide.over(shown: 0)
            : page > index ? StackSlide.under(covered: 1) : StackSlide.over(shown: 1)
        placement.shadow = 0
        return placement
    }

    /// How much of the page, from the left, the selected page covers (in
    /// widths): hidden there, as the pages are see-through. Moves with the
    /// page on top, in the same animation.
    func covered(_ page: Int) -> CGFloat {
        page > index ? 1 : 0
    }

    /// Drawn above the pages on its right.
    func zIndex(of page: Int) -> Double {
        -Double(page)
    }
}

/// The sidebar's move from one page to the next (the downloads and the
/// first space, one space and the next): the page on the left slides over
/// the other, which steps back, smaller and dimmed.
enum StackSlide {
    /// The move's curve, the same for the downloads and the spaces (a click
    /// or a swipe).
    static let animation: Animation = .spring(response: 0.45, dampingFraction: 0.88)

    struct Placement: Equatable {
        /// In widths of the page.
        var offset: CGFloat
        var scale: CGFloat
        var opacity: CGFloat
        /// For a page with a background of its own (the downloads).
        var shadow: Double
    }

    /// The page on top: 0 out to the left, 1 in place.
    static func over(shown: CGFloat) -> Placement {
        Placement(offset: shown - 1, scale: 1, opacity: 1, shadow: 0.08 * Double(shown))
    }

    /// The page under it: 0 in place, 1 covered.
    static func under(covered: CGFloat) -> Placement {
        Placement(offset: 0.12 * covered, scale: 1 - 0.06 * covered, opacity: 1 - 0.5 * covered, shadow: 0)
    }
}

extension View {
    /// Placed as `placement` says, in a page `width` wide (its shadow is
    /// the caller's: `stackSlideShadow`).
    func stackSlide(_ placement: StackSlide.Placement, width: CGFloat) -> some View {
        offset(x: width * placement.offset)
            .scaleEffect(placement.scale, anchor: .center)
            .opacity(placement.opacity)
    }

    func stackSlideShadow(_ placement: StackSlide.Placement) -> some View {
        shadow(color: .black.opacity(placement.shadow), radius: 8, x: 4, y: 0)
    }
}

/// The spaces' pages in the sidebar, stacked (`StackSlide`), the selected
/// one in front: animated when the selection changes inside an animation (a swipe, a
/// click on a space), at once otherwise. Plain SwiftUI: AppKit's page
/// controller crashed when the sidebar changed during its own swipe tracking
/// or its bounce. Swipes are read by the sidebar (`HorizontalSwipeMonitor`).
struct SpacePager<Page, Content: View>: View {
    let pages: [Page]
    let selection: Int
    let id: KeyPath<Page, String>
    @ViewBuilder let content: (Page) -> Content

    /// The page left by the last move, drawn until the move has surely
    /// ended: known in the very update that selects the next page (the one
    /// that carries the animation), not after it.
    @State private var memory = SpacePagerMemory()
    /// Redraws once the page left is let go.
    @State private var released = 0
    @State private var leavingEnd: Task<Void, Never>?

    /// Longer than the move (`StackSlide.animation`, settled within a
    /// second).
    static var leavingDuration: Duration {
        .milliseconds(1200)
    }

    private struct Entry: Identifiable {
        let id: String
        let position: Int
    }

    /// The selected page's identifier: a move is a change of it (a space
    /// deleted can leave the index as it was).
    private var selectedID: String? {
        pages.indices.contains(selection) ? pages[selection][keyPath: id] : nil
    }

    private var entries: [Entry] {
        pages.indices.map { Entry(id: pages[$0][keyPath: id], position: $0) }
    }

    var body: some View {
        // `released` read here: a release redraws.
        let leaving = memory.note(selectedID, releases: released)
        let leavingIndex = leaving.flatMap { leaving in pages.firstIndex { $0[keyPath: id] == leaving } }
        let layout = SpacePagerLayout(count: pages.count, selection: selection, leaving: leavingIndex)
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                // By the page's identifier: a space deleted or moved keeps
                // each page's state with its own space.
                ForEach(entries) { entry in
                    let position = entry.position
                    let page = pages[position]
                    Group {
                        if layout.draws(position) {
                            content(page)
                        } else {
                            Color.clear
                        }
                    }
                    // Moves with its placement, without fading in or out.
                    .transition(.identity)
                    .frame(width: width, height: geometry.size.height)
                    .stackSlide(layout.placement(of: position), width: width)
                    // In the pager's frame (an offset or a scale doesn't
                    // move it): cut where the page on top is.
                    .mask(alignment: .trailing) {
                        Rectangle().frame(width: width * (1 - layout.covered(position)))
                    }
                    .zIndex(layout.zIndex(of: position))
                    // Only the page shown takes clicks and drops: the page
                    // left is drawn for a moment, on top or under it.
                    .allowsHitTesting(position == layout.index)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .clipped()
        .contentShape(Rectangle())
        .background(SpacePagerFrame())
        .onChange(of: selectedID) {
            leavingEnd?.cancel()
            leavingEnd = Task { @MainActor in
                try? await Task.sleep(for: Self.leavingDuration)
                guard !Task.isCancelled else { return }
                memory.release()
                released += 1
            }
        }
        .onDisappear {
            leavingEnd?.cancel()
            memory.reset()
        }
    }
}

/// The page shown and the page left, kept outside SwiftUI's state: noted
/// while the body is computed, so the page left is drawn from the update
/// that selects the next one. Not observed: changing it redraws nothing.
@MainActor
final class SpacePagerMemory {
    private(set) var shown: String?
    private(set) var leaving: String?
    private(set) var releases = 0

    /// The page selected now: the one before, if it changed, is the page
    /// left. `releases`: how many releases the pager has made, read by its
    /// body so that each one redraws it.
    func note(_ selected: String?, releases: Int = 0) -> String? {
        self.releases = releases
        if let shown, shown != selected {
            leaving = shown
        }
        if leaving == selected { leaving = nil }
        shown = selected
        return leaving
    }

    /// The move has ended: the page left is no longer drawn.
    func release() {
        leaving = nil
    }

    /// Off screen: back to nothing shown.
    func reset() {
        shown = nil
        leaving = nil
    }
}

/// Marks where the pager is in its window (tests drop files on the sidebar).
private struct SpacePagerFrame: NSViewRepresentable {
    func makeNSView(context: Context) -> SpacePagerFrameView {
        SpacePagerFrameView()
    }

    func updateNSView(_ nsView: SpacePagerFrameView, context: Context) {}
}

final class SpacePagerFrameView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
