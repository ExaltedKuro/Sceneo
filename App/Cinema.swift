import SwiftUI

enum Cinema {
    static let ink = Color(red: 0.026, green: 0.021, blue: 0.044)
    static let panel = Color(red: 0.092, green: 0.078, blue: 0.14)
    static let lilac = Color(red: 0.76, green: 0.65, blue: 1)
    static let purple = Color(red: 0.44, green: 0.26, blue: 0.83)
    static let silver = Color(red: 0.84, green: 0.84, blue: 0.91)
    static let gold = Color(red: 1, green: 0.82, blue: 0.51)
    static let beam = LinearGradient(colors: [purple, lilac, gold], startPoint: .leading, endPoint: .trailing)
    static let velvet = LinearGradient(colors: [Color(red: 0.38, green: 0.22, blue: 0.67), purple],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
}

struct NightBackdrop: View {
    var body: some View {
        Cinema.ink.overlay {
            RadialGradient(colors: [Cinema.purple.opacity(0.26), .clear],
                           center: UnitPoint(x: 0.12, y: 0), startRadius: 0, endRadius: 470)
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct SceneoMark: View {
    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                Image(systemName: "play.fill").font(.system(size: 23, weight: .heavy))
                    .foregroundStyle(Cinema.beam)
                Image(systemName: "sparkle").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Cinema.gold).offset(x: 9, y: -10)
            }
            Text("Sceneo").font(.system(.title2, design: .rounded, weight: .heavy)).tracking(-0.7)
                .foregroundStyle(LinearGradient(colors: [.white, Cinema.silver], startPoint: .top, endPoint: .bottom))
        }.accessibilityElement(children: .ignore).accessibilityLabel("Sceneo")
    }
}

struct CinemaButton: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white)
            .padding(.horizontal, 20).frame(minHeight: 52).background(Cinema.velvet, in: Capsule())
            .overlay { Capsule().stroke(.white.opacity(0.24)) }
            .shadow(color: Cinema.purple.opacity(0.32), radius: 14, y: 5)
            .opacity(configuration.isPressed ? 0.76 : 1)
            .scaleEffect(configuration.isPressed && !reduced ? 0.975 : 1)
            .animation(reduced ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct ShelfHeading: View {
    let title: String
    var detail: String = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(.title3, design: .rounded, weight: .bold))
            Spacer()
            if !detail.isEmpty { Text(detail).font(.caption.monospacedDigit()).foregroundStyle(Cinema.silver) }
        }.padding(.horizontal, 20)
    }
}

// Draw a quiet, static landscape at the card's actual size, including on iPad.
struct Dusk: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let rect = CGRect(origin: .zero, size: size)
            let moon = CGPoint(x: w * 0.74, y: h * 0.27)
            context.fill(Path(rect), with: .radialGradient(Gradient(colors: [
                Color(red: 0.86, green: 0.54, blue: 0.61), Cinema.purple,
                Color(red: 0.19, green: 0.10, blue: 0.37), Cinema.ink
            ]), center: moon, startRadius: 0, endRadius: max(w, h) * 0.88))
            for i in 1...66 {
                let x = w * CGFloat((i * 137) % 101) / 101
                let y = h * CGFloat((i * i * 23) % 83) / 155
                let d: CGFloat = i % 4 == 0 ? 2 : 1
                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)), with: .color(.white.opacity(0.7)))
            }
            let r = min(w, h) * 0.085
            context.fill(Path(ellipseIn: CGRect(x: moon.x - r, y: moon.y - r, width: 2*r, height: 2*r)),
                         with: .color(Cinema.gold))
            for layer in 0..<4 {
                let depth = CGFloat(layer)
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h))
                for step in 0...90 {
                    let t = CGFloat(step) / 90
                    let ridge = 0.44 + depth * 0.10 + 0.09 * sin(t * 6 + depth * 2)
                    let edge = 0.035 * cos(t * 18 - depth) + 0.013 * sin(t * 65)
                    path.addLine(to: CGPoint(x: w*t, y: h*(ridge+edge)))
                }
                path.addLine(to: CGPoint(x: w, y: h))
                path.closeSubpath()
                context.fill(path, with: .color(Cinema.ink.opacity(0.36 + Double(layer) * 0.17)))
            }
        }.accessibilityHidden(true)
    }
}

struct ArtworkFrame: ViewModifier {
    var radius: CGFloat = 18
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.clipShape(shape).overlay {
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.29), Cinema.lilac.opacity(0.09),
                .white.opacity(0.14)], startPoint: .topLeading, endPoint: .bottomTrailing))
        }.shadow(color: .black.opacity(0.26), radius: 8, y: 5)
    }
}

struct SavedPick: Identifiable {
    let movie: Movie
    let folder: SharedFolder?
    var id: String { (folder?.id.uuidString ?? "local") + movie.id }
    var remote: URL? {
        guard let folder, let address = movie.id.split(separator: "|").first,
              let url = URL(string: String(address)), url.absoluteString.hasPrefix(folder.root.absoluteString) else { return nil }
        return url
    }
}

@MainActor final class SavedTitles: ObservableObject {
    @Published private(set) var remote = [SavedPick]()
    @Published private(set) var failed = false
    private var revision = UUID()

    func reload(_ shares: [SharedFolder]) async {
        let token = UUID()
        revision = token
        let result = await Task.detached(priority: .utility) { () -> ([SavedPick], Bool) in
            var rows = [SavedPick]()
            var failed = false
            for folder in shares where FileManager.default.fileExists(atPath: folder.database.path) {
                do {
                    let movies = try Catalog(path: folder.database.path).savedTitles()
                    rows += movies.map { SavedPick(movie: $0, folder: folder) }.filter { $0.remote != nil }
                } catch { failed = true }
            }
            return (rows, failed)
        }.value
        guard revision == token, !Task.isCancelled else { return }
        remote = result.0
        failed = result.1
    }

    func all(in library: Library) -> [SavedPick] {
        library.movies.filter { $0.favorite || $0.queued }.map { SavedPick(movie: $0, folder: nil) } + remote
    }
}

struct SavedCover: View {
    @EnvironmentObject private var library: Library
    let pick: SavedPick
    @State private var still: CGImage?
    var body: some View {
        if let folder = pick.folder, let url = pick.remote {
            Cinema.panel.overlay {
                if let still { Image(decorative: still, scale: 1).resizable().scaledToFill() }
                else { Dusk() }
            }.clipped().task(id: pick.id) {
                let revision = String(pick.movie.id.dropFirst(url.absoluteString.count))
                let entry = NetworkEntry(url: url, folder: false, revision: revision)
                still = await Stills.shared.savedImage(entry, root: folder.root)
                if still == nil, let video = WatchHistory.shared.items.first(where: { $0.movieID == pick.movie.id && $0.shareID == folder.id }) {
                    still = await Stills.shared.frame(video.poster, poster: true)
                }
            }
        } else { Artwork(url: library.url(pick.movie)) }
    }
}

struct PickLink<Content: View>: View {
    let pick: SavedPick
    let open: (WatchedVideo) -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let folder = pick.folder, let url = pick.remote {
            Button {
                open(WatchedVideo(id: UUID(), movieID: pick.movie.id, title: pick.movie.title,
                                  shareID: folder.id, remote: url))
            } label: { content() }
        } else { NavigationLink { Details(id: pick.movie.id) } label: { content() } }
    }
}

struct MyList: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var saved: SavedTitles
    @State private var filter = 0
    let open: (WatchedVideo) -> Void

    var body: some View {
        let picks = saved.all(in: library).filter { filter == 0 || (filter == 1 ? $0.movie.queued : $0.movie.favorite) }
        VStack(spacing: 12) {
            Picker("Saved videos", selection: $filter) {
                Text("All").tag(0)
                Text("Watchlist").tag(1)
                Text("Favorites").tag(2)
            }.pickerStyle(.segmented).padding(.horizontal)
            if saved.failed { Text("Some saved titles could not be loaded.").font(.footnote).foregroundStyle(Cinema.gold) }
            if picks.isEmpty {
                ContentUnavailableView {
                    Label(filter == 2 ? "No favorites yet" : "Plan your next watch",
                          systemImage: filter == 2 ? "heart" : "bookmark")
                } description: {
                    Text(filter == 2 ? "Tap the heart on a video to save it here." : "Tap the bookmark on a video to add it to your watchlist.")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(picks) { pick in
                            PickLink(pick: pick, open: open) {
                                HStack(spacing: 14) {
                                    SavedCover(pick: pick).frame(width: 114, height: 74).modifier(ArtworkFrame(radius: 12))
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(pick.movie.title).font(.headline).lineLimit(2)
                                        Text(pick.folder?.title ?? "On device").font(.caption).foregroundStyle(Cinema.silver)
                                    }.multilineTextAlignment(.leading)
                                    Spacer()
                                    Image(systemName: pick.movie.favorite ? "heart.fill" : "bookmark.fill")
                                        .foregroundStyle(pick.movie.favorite ? Cinema.gold : Cinema.lilac)
                                }.padding(10).background(Cinema.panel, in: RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain)
                        }
                    }.padding()
                }
            }
        }.background { NightBackdrop() }
    }
}
