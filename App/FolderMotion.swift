import SwiftUI

// Retain only geometry and the filter on each level. Large directory grids
// can be released while the child is on screen.
@MainActor final class FolderMotion: ObservableObject {
    struct Origin {
        let name: String
        let frame: CGRect
        let scrollAnchor: CGFloat
        let query: String
    }
    struct Flight: Identifiable {
        let id = UUID()
        let origin: Origin
        let returning: Bool
    }
    let space = UUID()
    private var history = [String: Origin]()
    private var visible = [String: Origin]()
    private(set) var restore: Origin?
    @Published var flight: Flight?

    func observe(_ frames: [Int: CGRect], titles: (Int) -> String?, viewport: CGRect) {
        var next = [String: Origin]()
        for (i, rect) in frames {
            guard let name = titles(i), rect.width > 0 else { continue }
            let anchor = rect.minY / max(1, viewport.height - rect.height)
            let box = CGRect(x: viewport.minX + rect.minX, y: viewport.minY + rect.minY,
                             width: rect.width, height: min(rect.height, rect.width / 0.76))
            next[name] = Origin(name: name, frame: box, scrollAnchor: anchor, query: "")
        }
        visible = next
    }

    func enter(_ key: String, title: String, filter: String) {
        restore = nil
        guard let tile = visible[title] else { history[key] = nil; return }
        let source = Origin(name: title, frame: tile.frame, scrollAnchor: tile.scrollAnchor, query: filter)
        history[key] = source
        flight = Flight(origin: source, returning: false)
    }

    func leave(_ key: String) -> String {
        restore = history.removeValue(forKey: key)
        guard let restore else { return "" }
        flight = Flight(origin: restore, returning: true)
        return restore.query
    }
}

private struct FolderFlight: View {
    let trip: FolderMotion.Flight
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var moved = false
    @State private var faded = false

    var body: some View {
        GeometryReader { proxy in
            let full = CGRect(origin: .zero, size: proxy.size)
            let expanded = trip.returning != moved
            let rect = reduce || expanded ? full : trip.origin.frame
            RoundedRectangle(cornerRadius: expanded ? 26 : 16, style: .continuous)
                .fill(LinearGradient(colors: [Cinema.purple.opacity(0.6), Cinema.panel, Cinema.ink],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .background(Cinema.ink, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    Image(systemName: "folder").font(.system(size: 36, weight: .medium))
                        .foregroundStyle(Cinema.lilac)
                        .scaleEffect(expanded ? 1.65 : 1)
                        .opacity(expanded ? 0.35 : 1)
                }
                .overlay { RoundedRectangle(cornerRadius: 16).stroke(Cinema.lilac.opacity(0.32)) }
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .opacity(faded ? 0 : 1)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task {
            if !reduce {
                withAnimation(.smooth(duration: 0.32)) { moved = true }
                try? await Task.sleep(for: .milliseconds(215))
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) { faded = true }
            try? await Task.sleep(for: .milliseconds(165))
            if !Task.isCancelled { done() }
        }
    }
}

extension View {
    func swipeBack(enabled: Bool = true, excluding: CGRect = .zero, action: @escaping () -> Void) -> some View {
        modifier(SwipeBack(enabled: enabled, excluding: excluding, action: action))
    }

    @MainActor func folderStage(_ motion: FolderMotion, enabled: Bool, back: @escaping () -> Void) -> some View {
        coordinateSpace(name: motion.space)
            .swipeBack(enabled: enabled && motion.flight == nil, action: back)
            .overlay {
                if let trip = motion.flight {
                    FolderFlight(trip: trip) {
                        if motion.flight?.id == trip.id { motion.flight = nil }
                    }.id(trip.id)
                }
            }
            .clipped()
    }
}

private struct SwipeBack: ViewModifier {
    let enabled: Bool
    let excluding: CGRect
    let action: () -> Void
    @State private var width: CGFloat = 0
    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 22).onEnded { event in
                if enabled && !excluding.contains(event.startLocation) && PlaybackPolicy.backSwipe(start: event.startLocation.x, width: width,
                    dx: event.translation.width, dy: event.translation.height) { action() }
            })
    }
}
