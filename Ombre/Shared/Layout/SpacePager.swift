import AppKit
import SwiftUI

/// Which pages the pager draws: the one in place, those it leaves while
/// the move runs, and the one about to come (drawn beside it first, so that
/// it slides in: an AppKit view made during the move would be put at its end
/// place at once, over the other page). The others are empty frames: a space
/// not shown costs nothing.
struct SpacePagerLayout: Equatable {
    let count: Int
    let index: Int
    let leaving: Set<Int>
    let arriving: Int?

    init(count: Int, selection: Int, leaving: Set<Int>, arriving: Int? = nil) {
        self.count = count
        let index = count == 0 ? 0 : min(max(selection, 0), count - 1)
        self.index = index
        let valid = { (page: Int?) in page.flatMap { (0 ..< count).contains($0) && $0 != index ? $0 : nil } }
        self.leaving = Set(leaving.compactMap(valid))
        self.arriving = valid(arriving)
    }

    func draws(_ page: Int) -> Bool {
        page == index || leaving.contains(page) || page == arriving
    }

    /// A carousel: pages side by side, the selected one in place; the
    /// others a whole width to the left or right, so two pages never
    /// overlap while they move.
    func offset(of page: Int) -> CGFloat {
        CGFloat(page - index)
    }
}

/// The move between the downloads and the first space: the downloads slide
/// over the space, which steps back, smaller and dimmed. Its curve is also
/// the spaces' carousel's.
enum StackSlide {
    /// The move's curve, the same for the downloads and the spaces' carousel
    /// (a click or a swipe).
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

/// The spaces' pages in the sidebar, side by side, moved to the selected
/// one like a carousel: animated when the selection changes inside an animation (a swipe, a
/// click on a space), at once otherwise. Plain SwiftUI: AppKit's page
/// controller crashed when the sidebar changed during its own swipe tracking
/// or its bounce. Swipes are read by the sidebar (`HorizontalSwipeMonitor`).
struct SpacePager<Page, Content: View>: View {
    let pages: [Page]
    let selection: Int
    let id: KeyPath<Page, String>
    @ViewBuilder let content: (Page) -> Content

    /// The pages in place, about to come and left (`SpacePagerMemory`).
    @State private var memory = SpacePagerMemory()
    /// Redraws after a step of the move.
    @State private var step = 0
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
        let ids = pages.map { $0[keyPath: id] }
        // `step` read here: each step of the move redraws.
        let state = memory.note(selectedID, step: step, exists: ids.contains)
        let place = { (page: String?) in page.flatMap { ids.firstIndex(of: $0) } }
        let layout = SpacePagerLayout(
            count: pages.count,
            selection: place(state.shown) ?? selection,
            leaving: Set(state.leaving.compactMap(place)),
            arriving: place(state.arriving)
        )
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
                    // Slides with the others, without fading in or out.
                    .transition(.identity)
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: width * layout.offset(of: position))
                    // Only the page shown takes clicks and drops: the page
                    // left is drawn beside it for a moment.
                    .allowsHitTesting(position == layout.index)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .clipped()
        .contentShape(Rectangle())
        .background(SpacePagerFrame())
        // The animation of the update that selected the page, if any.
        .transaction { memory.animation = $0.animation }
        .onChange(of: selectedID) {
            // Used once: a later change without animation stays instant.
            let animation = memory.animation
            memory.animation = nil
            move(animation: animation)
        }
        .onDisappear {
            leavingEnd?.cancel()
            memory.reset()
        }
    }

    /// The page selected is drawn beside the one in place: once it is (the
    /// next turn), both slide, as the selection's change was animated. The
    /// page left is let go when the move has surely ended.
    private func move(animation: Animation?) {
        leavingEnd?.cancel()
        let advance: @MainActor () -> Void = {
            withTransaction(Transaction(animation: animation)) {
                memory.advance()
                step += 1
            }
        }
        if animation == nil { advance() } else { DispatchQueue.main.async { advance() } }
        leavingEnd = Task { @MainActor in
            try? await Task.sleep(for: Self.leavingDuration)
            guard !Task.isCancelled else { return }
            memory.release()
            step += 1
        }
    }
}

/// The page in place, the one about to come and the pages left, kept outside
/// SwiftUI's state: noted while the body is computed, so a page selected is
/// drawn from the update that selects it. Not observed: changing it redraws
/// nothing.
@MainActor
final class SpacePagerMemory {
    struct State: Equatable {
        var shown: String?
        var arriving: String?
        /// Several after quick moves (two swipes): each stays drawn until
        /// the last move has ended.
        var leaving: [String] = []
    }

    private(set) var state = State()
    /// The pager's last update's animation.
    var animation: Animation?
    /// The pager's steps, read by its body so that each one redraws it.
    private(set) var step = 0

    /// The page selected now: in place if nothing is (or what was is gone),
    /// otherwise about to come until `advance`.
    func note(_ selected: String?, step: Int = 0, exists: (String) -> Bool = { _ in true }) -> State {
        self.step = step
        if let shown = state.shown, exists(shown) {
            state.arriving = selected == shown ? nil : selected
        } else {
            state.shown = selected
            state.arriving = nil
        }
        let drawn = [state.shown, state.arriving]
        state.leaving.removeAll(where: drawn.contains)
        return state
    }

    /// The page about to come goes in place; the one there is left.
    func advance() {
        guard let arriving = state.arriving else { return }
        if let shown = state.shown, !state.leaving.contains(shown) { state.leaving.append(shown) }
        state.shown = arriving
        state.arriving = nil
    }

    /// The move has ended: the page left is no longer drawn.
    func release() {
        state.leaving = []
    }

    /// Off screen: back to nothing shown.
    func reset() {
        state = State()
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
