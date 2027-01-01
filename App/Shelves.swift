import SwiftUI
import AVFoundation
import CryptoKit
import ImageIO

struct WatchedVideo: Codable, Identifiable, Equatable {
    let id: UUID
    let movieID: String
    let title: String
    let shareID: UUID?
    let remote: URL?
    var cloud: IndexedPath? = nil
    var position: Double? = nil
    var duration: Double? = nil
    var poster: URL { SharedFolder.base.appending(path: id.uuidString + ".jpg") }
}

@MainActor final class WatchHistory: ObservableObject {
    static let shared = WatchHistory()
    @Published private(set) var items = [WatchedVideo]()
    @Published private(set) var failure = false
    private let file: URL

    init(file: URL = SharedFolder.base.appending(path: "history.json")) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do { items = try JSONDecoder().decode([WatchedVideo].self, from: Data(contentsOf: file)) }
            catch { failure = true }
        }
    }

    // Previous versions saved playback state but did not timestamp it.
    func migrate(_ library: Library, shares: [SharedFolder]) {
        guard !FileManager.default.fileExists(atPath: file.path), let catalog = library.catalog else { return }
        var previous = [WatchedVideo]()
        for folder in shares.reversed() where previous.count < 20 {
            guard FileManager.default.fileExists(atPath: folder.database.path),
                  let movies = try? Catalog(path: folder.database.path).previousPlays() else { continue }
            for movie in movies where previous.count < 20 {
                guard let address = movie.id.split(separator: "|").first, let url = URL(string: String(address)),
                      url.absoluteString.hasPrefix(folder.root.absoluteString) else { continue }
                previous.append(WatchedVideo(id: UUID(), movieID: movie.id, title: movie.title,
                                             shareID: folder.id, remote: url))
            }
        }
        for movie in (try? catalog.previousPlays()) ?? [] where previous.count < 20 {
            previous.append(WatchedVideo(id: UUID(), movieID: movie.id, title: movie.title, shareID: nil, remote: nil))
        }
        replace(previous)
    }

    private func replace(_ next: [WatchedVideo]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
            for old in items where !next.contains(where: { $0.id == old.id }) && old.remote != nil {
                try? FileManager.default.removeItem(at: old.poster)
            }
            items = next
            failure = false
        } catch { failure = true }
    }

    func remove(share: UUID? = nil, local: String? = nil) {
        replace(items.filter { share != nil ? $0.shareID != share : ($0.shareID != nil || $0.movieID != local) })
    }

    func checkpoint(_ movieID: String, share: UUID?, time: Double, duration: Double) {
        guard let i = items.firstIndex(where: { $0.movieID == movieID && $0.shareID == share }),
              items[i].position != time || items[i].duration != duration else { return }
        var next = items
        next[i].position = time
        next[i].duration = duration
        replace(next)
    }

    func savePoster(_ data: Data, for video: WatchedVideo) {
        guard items.contains(where: { $0.id == video.id }), !FileManager.default.fileExists(atPath: video.poster.path) else { return }
        try? data.write(to: video.poster, options: [.atomic, .completeFileProtection])
        objectWillChange.send()
    }

    func record(_ movie: Movie, share: UUID?, remote: URL?, stream: NetworkStream? = nil, cloud: IndexedPath? = nil) {
        let previous = items.first { $0.shareID == share && $0.movieID == movie.id }
        let video = previous ?? WatchedVideo(id: UUID(), movieID: movie.id, title: movie.title,
                                             shareID: share, remote: remote, cloud: cloud)
        if items.first != video {
            replace([video] + Array(items.filter { $0.id != video.id }.prefix(19)))
        }
        guard let stream, let remote, !FileManager.default.fileExists(atPath: video.poster.path) else { return }
        Task {
            guard let data = await Stills.shared.poster(remote, stream: stream),
                  items.contains(where: { $0.id == video.id }) else { return }
            savePoster(data, for: video)
        }
    }
}

struct WatchShelf: View {
    @ObservedObject var history: WatchHistory
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var saved: SavedTitles
    let open: (WatchedVideo) -> Void
    let browse: () -> Void
    let choose: (SharedFolder) -> Void
    let addShare: () -> Void
    let addLocal: () -> Void
    let addCloud: () -> Void
    @State private var focused: UUID?

    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var cloud: CloudStore
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var selected: LibraryVideo?
    @State private var cloudReplay: CloudSelection?
    @State private var glow = false
    @State private var home = HomeSelection()

    private var visibleHistory: [WatchedVideo] {
        let ids = Set(shares.items.map(\.id) + cloud.links.map(\.id))
        return history.items.filter { $0.shareID.map(ids.contains) ?? true }
    }

    var body: some View {
        let videos = home.videos
        let recent = home.recent
        let last = visibleHistory.first
        let watched = home.watched
        let lead = watched ?? recent.first
        let related = home.related
        let key = [index.revision, library.revision, shares.items.hashValue, cloud.links.hashValue,
                   visibleHistory.map(\.id).hashValue]
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 25) {
                if history.failure { Text("Unable to load or save watch history.").padding(.horizontal) }
                if let lead {
                    feature(lead, progress: watched == nil ? nil : last, videos: videos)
                } else if visibleHistory.isEmpty { welcome }
                if !visibleHistory.isEmpty { carousel }
                if !recent.isEmpty { strip("Recently added", recent) }
                let picks = saved.all(in: library)
                if !picks.isEmpty { savedRow(picks) }
                if !related.isEmpty { strip("Picked for you", related) }
                if !shares.items.isEmpty { networks }
                if !cloud.links.isEmpty {
                    Button(action: addCloud) {
                        HStack {
                            Label("Cloud locations", systemImage: "cloud.fill")
                            Spacer()
                            Text(String(cloud.links.count))
                            Image(systemName: "chevron.right")
                        }.padding().background(Cinema.panel, in: RoundedRectangle(cornerRadius: 16))
                    }.padding(.horizontal, 20).tint(Cinema.lilac)
                }
                if videos.isEmpty && shares.items.isEmpty && cloud.links.isEmpty && visibleHistory.isEmpty { sources }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14)
        }
        .background { NightBackdrop() }
        .task(id: key) {
            let update = await HomeSelection.make(index.snapshot, local: library.movies, shares: shares.items,
                                                  links: cloud.links, history: visibleHistory)
            if !Task.isCancelled { home = update }
        }
        .onChange(of: shares.items) { _, _ in home = HomeSelection() }
        .onChange(of: cloud.links) { _, _ in home = HomeSelection() }
        .sheet(item: $selected) { VideoDestination(video: $0) }
        .sheet(item: $cloudReplay) { CloudBrowser(selection: $0) }
    }

    private func feature(_ item: LibraryVideo, progress: WatchedVideo?, videos: [LibraryVideo]) -> some View {
        let seconds = progress?.position ?? item.movie?.position ?? 0
        let resume = seconds > 0 && seconds < (progress?.duration ?? .infinity)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(resume ? "PICK UP HERE" : "SPOTLIGHT", systemImage: "sparkles")
                    .font(.caption2.bold()).tracking(1.6).foregroundStyle(Cinema.gold)
                Spacer()
            }
            Spacer(minLength: 114)
            Text(item.source).font(.caption.bold()).foregroundStyle(Cinema.silver)
            Text(item.title).font(.system(.largeTitle, design: .rounded, weight: .bold)).lineLimit(2)
            HStack(spacing: 12) {
                Button { selected = item } label: {
                    Label(resume ? "Resume" : "Watch", systemImage: "play.fill")
                }.buttonStyle(CinemaButton())
                if videos.count > 1 {
                    Button {
                        selected = videos.filter { $0.id != item.id }.randomElement()
                    } label: {
                        Label("Surprise me", systemImage: "shuffle").font(.subheadline.bold())
                            .padding(.horizontal, 14).frame(height: 50).background(.thinMaterial, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }.padding(20).frame(maxWidth: .infinity, minHeight: 320, alignment: .bottomLeading)
        .background {
            ZStack {
                LibraryCover(video: item).id(item.id)
                LinearGradient(colors: [.black.opacity(0.55), .clear, Cinema.ink.opacity(0.86), Cinema.ink],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .modifier(ArtworkFrame(radius: 26))
        .shadow(color: Cinema.purple.opacity(glow ? 0.32 : 0.13), radius: 18, y: 8)
        .onAppear {
            if !reducedMotion { withAnimation(.easeInOut(duration: 4).repeatForever()) { glow = true } }
        }.padding(.horizontal, 16)
    }

    private func strip(_ title: String, _ items: [LibraryVideo]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ShelfHeading(title: title).lineLimit(2)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 14) {
                    ForEach(items) { item in
                        Button { selected = item } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                LibraryCover(video: item).frame(width: 184, height: 106).modifier(ArtworkFrame(radius: 14))
                                Text(item.title).font(.subheadline.bold()).lineLimit(1)
                                Text(item.source).font(.caption).foregroundStyle(Cinema.silver).lineLimit(1)
                            }.frame(width: 184, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
            }.scrollIndicators(.hidden)
        }
    }

    private var sources: some View {
        VStack(spacing: 12) {
            ShelfHeading(title: "Add to your library")
            source("Cloud storage", "Browse drives connected through Files", "cloud.fill", addCloud)
            source("Shared folder", "Stream from a computer or NAS", "externaldrive.connected.to.line.below", addShare)
            source("Import video", "Keep a copy on this device", "square.and.arrow.down", addLocal)
        }
    }

    private func source(_ title: String, _ subtitle: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title3).foregroundStyle(Cinema.lilac)
                    .frame(width: 44, height: 44).background(Cinema.purple.opacity(0.22), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(Cinema.silver)
                }.multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Cinema.lilac).font(.caption.bold())
            }.padding(14).background(Cinema.panel, in: RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(.plain).padding(.horizontal, 20)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer(minLength: 115)
            Text("Settle in.").font(.system(.largeTitle, design: .rounded, weight: .heavy))
            Text("Pick a video to start your recently watched shelf.")
                .foregroundStyle(Cinema.silver).fixedSize(horizontal: false, vertical: true)
            Button(action: browse) {
                Label("Browse Library", systemImage: "play.fill")
            }.buttonStyle(CinemaButton())
        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            .background { Dusk() }.modifier(ArtworkFrame(radius: 26)).padding(.horizontal, 20)
    }

    private var carousel: some View {
        let number = (visibleHistory.firstIndex { $0.id == focused } ?? 0) + 1
        return VStack(spacing: 14) {
            ShelfHeading(title: "Continue watching", detail: "\(number) / \(visibleHistory.count)")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(visibleHistory) { video in
                        if let row = video.cloud, let link = cloud.links.first(where: { $0.id == row.source }) {
                            Button { cloudReplay = CloudSelection(link, target: row) } label: {
                                card(video, image: row.artwork, source: link.provider.rawValue, progress: video.position ?? 0)
                            }
                        } else if let shareID = video.shareID, let folder = shares.items.first(where: { $0.id == shareID }) {
                            Button { open(video) } label: {
                                card(video, image: video.poster, source: folder.title, progress: video.position ?? 0)
                            }
                        } else if video.shareID == nil, let movie = library.movies.first(where: { $0.id == video.movieID }) {
                            NavigationLink { Details(id: movie.id) } label: {
                                card(video, image: library.url(movie), source: "On device", progress: movie.position)
                            }
                        }
                    }
                }.scrollTargetLayout()
            }
            .buttonStyle(.plain)
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .scrollPosition(id: $focused)
            .onChange(of: visibleHistory.first?.id) { _, value in focused = value }
        }
    }

    private func card(_ video: WatchedVideo, image: URL, source: String, progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 102)
            Label(source, systemImage: video.cloud != nil ? "cloud" : (video.remote == nil ? "internaldrive" : "network"))
                .font(.caption.weight(.semibold)).foregroundStyle(Cinema.silver).lineLimit(1)
            Text(video.title).font(.system(.title2, design: .rounded, weight: .bold))
                .multilineTextAlignment(.leading).lineLimit(2, reservesSpace: true)
            HStack {
                Image(systemName: "play.fill").font(.callout.bold()).frame(width: 40, height: 40)
                    .foregroundStyle(Cinema.ink).background(Cinema.silver, in: Circle())
                if progress > 0 {
                    Text("Resume").font(.headline)
                    Spacer()
                    if let length = video.duration, length > progress {
                        Text(VideoTiming.label(length - progress) + " left")
                            .font(.caption.monospacedDigit()).foregroundStyle(Cinema.gold)
                    } else {
                        Text(Duration.seconds(progress).formatted(.time(pattern: .hourMinuteSecond)))
                            .font(.caption.monospacedDigit()).foregroundStyle(Cinema.gold)
                    }
                } else { Text("Watch again").font(.headline) }
            }
            if let duration = video.duration, duration > 0, progress > 0 {
                ProgressView(value: min(1, progress / duration)).tint(Cinema.gold)
                    .accessibilityLabel("Playback progress")
            }
        }.padding(20)
        .frame(maxWidth: .infinity, minHeight: 300, alignment: .bottomLeading)
        .background {
            ZStack {
                Dusk()
                Artwork(url: image, poster: video.remote != nil || video.cloud != nil)
                    .id(video.remote == nil || FileManager.default.fileExists(atPath: image.path))
                LinearGradient(stops: [.init(color: .clear, location: 0.15),
                                       .init(color: Cinema.ink.opacity(0.78), location: 0.63),
                                       .init(color: Cinema.ink, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .modifier(ArtworkFrame(radius: 25))
        .containerRelativeFrame(.horizontal) { width, _ in min(640, width * 0.93) }
    }

    private var networks: some View {
        VStack(spacing: 12) {
            ShelfHeading(title: "Your libraries")
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(shares.items) { folder in
                        Button { choose(folder) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill").font(.title3)
                                    .foregroundStyle(Cinema.lilac).frame(width: 42, height: 42)
                                    .background(Cinema.purple.opacity(0.22), in: RoundedRectangle(cornerRadius: 13))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(folder.title).font(.headline).lineLimit(1)
                                    Text(folder.kind.rawValue).font(.caption2.bold()).tracking(1.5).foregroundStyle(Cinema.silver)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Cinema.lilac)
                            }.padding(12).frame(width: 210).background(Cinema.panel, in: RoundedRectangle(cornerRadius: 19))
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
            }.scrollIndicators(.hidden)
        }
    }

    private func savedRow(_ picks: [SavedPick]) -> some View {
        VStack(spacing: 12) {
            ShelfHeading(title: "My List")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 14) {
                    ForEach(picks.prefix(12)) { pick in
                        PickLink(pick: pick, open: open) {
                            VStack(alignment: .leading, spacing: 9) {
                                SavedCover(pick: pick).frame(width: 168, height: 104).modifier(ArtworkFrame(radius: 14))
                                    .overlay(alignment: .topTrailing) {
                                        Image(systemName: pick.movie.favorite ? "heart.fill" : "bookmark.fill")
                                            .font(.caption).foregroundStyle(Cinema.gold).padding(8)
                                            .background(.black.opacity(0.65), in: Circle()).padding(7)
                                    }
                                Text(pick.movie.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            }.frame(width: 168, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
            }.scrollIndicators(.hidden)
        }
    }

    private var imports: some View {
        VStack(spacing: 12) {
            ShelfHeading(title: "On your device", detail: "\(library.movies.count)")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(library.movies.prefix(12)) { movie in
                        NavigationLink { Details(id: movie.id) } label: {
                            GalleryTile(title: movie.title, icon: nil, url: library.url(movie), favorite: movie.favorite)
                                .frame(width: 122)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
            }.scrollIndicators(.hidden)
        }
    }
}

actor Stills {
    static let shared = Stills()
    private let cache = NSCache<NSString, CGImage>()
    private var active = Set<String>()
    private var waitingVisible = 0
    private var generation = 0
    private var directory: URL { SharedFolder.base.appending(path: "Artwork") }

    private func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func removeLocal(_ id: String) {
        let key = digest("local\n" + id)
        cache.removeObject(forKey: key as NSString)
        try? FileManager.default.removeItem(at: directory.appending(path: digest("local")).appending(path: key + ".jpg"))
    }

    func clear(root: URL? = nil) {
        generation += 1
        cache.removeAllObjects()
        let location = root.map { directory.appending(path: digest($0.absoluteString)) } ?? directory
        try? FileManager.default.removeItem(at: location)
    }

    // Probe the JPEG without decoding it or evicting visible images from NSCache.
    private func saved(_ file: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else { return false }
        return CGImageSourceGetStatus(source) == .statusComplete
    }

    func savedPoster(_ row: IndexedPath) -> Bool {
        saved(row.artwork)
    }

    private func previewKey(_ url: URL, scope: String, revision: String, mediaID: String? = nil) -> String {
        let id = url.isFileURL ? url.lastPathComponent : url.absoluteString
        return digest(scope + "\n" + (mediaID ?? (id + revision)))
    }

    func cachedLocal(_ url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        if url.pathExtension.lowercased() == "jpg" { return UIImage(contentsOfFile: url.path)?.cgImage }
        let key = previewKey(url, scope: "local", revision: "")
        if let hit = cache.object(forKey: key as NSString) { return hit }
        return UIImage(contentsOfFile: directory.appending(path: digest("local")).appending(path: key + ".jpg").path)?.cgImage
    }

    func savedImage(_ entry: NetworkEntry, root: URL) -> CGImage? {
        let scope = root.absoluteString
        let key = previewKey(entry.url, scope: scope, revision: entry.revision)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let url = directory.appending(path: digest(scope)).appending(path: key + ".jpg")
        guard let image = UIImage(contentsOfFile: url.path)?.cgImage else { return nil }
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return image
    }

    func warm(_ nearby: [NetworkEntry], root: URL) async {
        for entry in nearby where !entry.folder && NetworkBrowser.isVideo(entry.url) {
            guard !Task.isCancelled, waitingVisible == 0 else { return }
            _ = savedImage(entry, root: root)
            await Task.yield()
        }
    }

    // Only prune artwork in a fully listed scope, never after an incomplete walk.
    func clean(active ids: Set<String>?, confirmed: [(URL?, UUID, [IndexedPath])]) async -> Int {
        var removed = 0
        let fm = FileManager.default
        func prune(_ location: URL, keep: Set<String>) {
            guard let files = try? fm.contentsOfDirectory(at: location, includingPropertiesForKeys: nil) else { return }
            for file in files where file.pathExtension == "jpg" && !keep.contains(file.lastPathComponent) {
                if Task.isCancelled { return }
                if (try? fm.removeItem(at: file)) != nil { removed += 1 }
            }
        }
        if let ids {
            let keep = Set(ids.map { digest("local\n" + $0) + ".jpg" })
            prune(directory.appending(path: digest("local")), keep: keep)
        }
        for (root, id, rows) in confirmed {
            var keep = Set<String>()
            for (i, row) in rows.enumerated() where !row.folder {
                if i.isMultiple(of: 100) { await Task.yield() }
                if Task.isCancelled { return removed }
                if let root, let url = try? row.url(in: root) {
                    keep.insert(previewKey(url, scope: root.absoluteString, revision: row.revision) + ".jpg")
                } else if root == nil { keep.insert(row.artwork.lastPathComponent) }
            }
            let scope = root.map { digest($0.absoluteString) } ?? "cloud-" + id.uuidString
            prune(directory.appending(path: scope), keep: keep)
        }
        return removed
    }

    struct Counts {
        var cached = 0
        var generated = 0
        var failed = 0
        var missing = 0
        var total: Int { cached + generated + failed + missing }
        var summary: String {
            var text = "\(cached) cached · \(generated) new"
            if missing > 0 { text += " · \(missing) unavailable" }
            if failed > 0 { text += " · \(failed) failed" }
            return text
        }
        mutating func add(_ other: Counts) {
            cached += other.cached
            generated += other.generated
            failed += other.failed
            missing += other.missing
        }
    }

    func prepare(_ entries: [NetworkEntry], using server: NetworkConnection?,
                 progress: (@MainActor (Counts) -> Void)? = nil) async -> Counts {
        let scope = server?.root.absoluteString ?? "local"
        let location = directory.appending(path: digest(scope))
        return await withTaskGroup(of: Bool.self) { group in
            var counts = Counts()
            var pending = 0
            for video in entries where !video.folder && NetworkBrowser.isVideo(video.url) {
                if Task.isCancelled { break }
                let key = previewKey(video.url, scope: scope, revision: video.revision)
                let cached = saved(location.appending(path: key + ".jpg"))
                if cached {
                    counts.cached += 1
                } else if server != nil && !PreviewNetwork.shared.permitted {
                    counts.missing += 1
                } else {
                    group.addTask(priority: .utility) {
                        await self.frame(video.url, connection: server, revision: video.revision, bulk: true) != nil
                    }
                    pending += 1
                    if pending == 2 {
                        if await group.next() == true { counts.generated += 1 } else { counts.failed += 1 }
                        pending -= 1
                    }
                }
                if counts.total.isMultiple(of: 32) || !cached {
                    await progress?(counts)
                    await Task.yield()
                }
            }
            for await success in group {
                if success { counts.generated += 1 } else { counts.failed += 1 }
            }
            return counts
        }
    }

    init() {
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 64
    }

    func poster(_ url: URL, stream: NetworkStream) async -> Data? {
        guard let image = await frame(url, stream: stream) else { return nil }
        return jpeg(image)
    }

    func jpeg(_ image: CGImage) -> Data? {
        UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }

    static func usable(_ image: CGImage) -> Bool {
        guard let context = CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let data = context.data else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 576)
        let mean = pixels.reduce(0) { $0 + Int($1) } / pixels.count
        return mean > 10 && pixels.reduce(0) { $0 + abs(Int($1) - mean) } > pixels.count * 4
    }

    func frame(_ url: URL, connection: NetworkConnection? = nil, stream: NetworkStream? = nil,
               poster: Bool = false, revision: String = "", cloud: IndexedPath? = nil, bulk: Bool = false) async -> CGImage? {
        if poster { return UIImage(contentsOfFile: url.path)?.cgImage }
        let scope = connection?.root.absoluteString ?? stream?.root.absoluteString ?? "local"
        let key = cloud?.artwork.lastPathComponent ?? previewKey(url, scope: scope, revision: revision, mediaID: stream?.mediaID)
        let location = cloud?.artwork.deletingLastPathComponent() ?? directory.appending(path: digest(scope))
        let file = cloud?.artwork ?? location.appending(path: key + ".jpg")
        let epoch = generation
        if !bulk { waitingVisible += 1 }
        defer { if !bulk { waitingVisible -= 1 } }
        while !Task.isCancelled {
            if let hit = cache.object(forKey: key as NSString) { return hit }
            if bulk && (connection != nil || stream != nil) && !PreviewNetwork.shared.permitted { return nil }
            if bulk && (ProcessInfo.processInfo.thermalState == .critical || ProcessInfo.processInfo.thermalState == .serious) {
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            if !active.contains(key) {
                if let image = UIImage(contentsOfFile: file.path)?.cgImage {
                    cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
                    return image
                }
                if active.count < (bulk ? 2 : 3) && (!bulk || waitingVisible == 0) {
                    if stream != nil && !bulk { break }
                    let busy = await FullPlayback.isBusy
                    if !busy && active.count < (bulk ? 2 : 3) && (!bulk || waitingVisible == 0) && !active.contains(key) { break }
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
            }
            try? await Task.sleep(for: .milliseconds(90))
        }
        guard !Task.isCancelled, epoch == generation else { return nil }
        active.insert(key)
        defer { active.remove(key) }
        let remote: NetworkStream?
        if let stream { remote = stream.previewStream() }
        else if let connection { remote = try? await connection.open(url) }
        else { remote = nil }
        guard !Task.isCancelled, url.isFileURL || remote != nil else { return nil }
        let asset = remote?.asset() ?? AVURLAsset(url: url)
        defer { if let remote { Task { @MainActor in remote.cancel() } } }
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        let preference = UserDefaults.standard.integer(forKey: "previewWidth")
        let width = CGFloat([360, 720, 1080].contains(preference) ? preference : 720)
        generator.maximumSize = CGSize(width: width, height: width * 9 / 16)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: min(0.3, duration * 0.03), preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        for fraction in [0.5, 0.58, 0.42, 0.66, 0.34] {
            guard !Task.isCancelled else { return nil }
            let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image, Self.usable(image) else { continue }
            guard !Task.isCancelled, generation == epoch else { return nil }
            if let data = jpeg(image) {
                try? FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
                try? data.write(to: file, options: [.atomic, .completeFileProtection])
            }
            cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
            return image
        }
        return nil
    }
}

struct Artwork: View {
    @Environment(\.previewRevision) private var refresh
    let url: URL
    var connection: NetworkConnection? = nil
    var revision = ""
    var poster = false
    @State private var still: CGImage?

    var body: some View {
        LinearGradient(colors: [.indigo, Color(red: 0.08, green: 0.09, blue: 0.18)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if let still {
                    Image(decorative: still, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "film").font(.title2).foregroundStyle(.white.opacity(0.7))
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: url.absoluteString + revision + (poster ? String(refresh) : "")) {
                guard !Task.isCancelled else { return }
                let image = await Stills.shared.frame(url, connection: connection, poster: poster, revision: revision)
                guard !Task.isCancelled else { return }
                still = image
                if connection != nil, let image,
                   let video = WatchHistory.shared.items.first(where: { $0.remote == url }),
                   !FileManager.default.fileExists(atPath: video.poster.path),
                   let data = await Stills.shared.jpeg(image) {
                    WatchHistory.shared.savePoster(data, for: video)
                }
            }
    }
}

struct FolderShelf: View {
    @EnvironmentObject private var shares: SharedFolders
    @State private var removing: SharedFolder?
    let open: (SharedFolder) -> Void
    let add: () -> Void

    var body: some View {
        Section {
            ForEach(shares.items) { folder in
                Button { open(folder) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "externaldrive.connected.to.line.below.fill")
                            .font(.title2).foregroundStyle(Cinema.lilac)
                            .frame(width: 48, height: 48)
                            .background(Cinema.purple.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.title).font(.headline).foregroundStyle(.primary)
                            Text("\(folder.kind.rawValue) · \(folder.root.host ?? "Server")").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.buttonStyle(.plain)
                .swipeActions(allowsFullSwipe: false) {
                    Button("Remove", role: .destructive) { removing = folder }
                }
                .contextMenu {
                    Button("Remove from Library", systemImage: "trash", role: .destructive) { removing = folder }
                }
            }
            Button("Add SMB folder", systemImage: "folder.badge.plus", action: add)
            if let error = shares.error { Text(error).foregroundStyle(.red) }
        } header: {
            Text("Network libraries")
        } footer: {
            if shares.items.isEmpty { Text("Browse folders on your PC and stream videos over your network.") }
        }
        .confirmationDialog("Remove this network library?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible,
            presenting: removing) { folder in
                Button("Remove from Library", role: .destructive) { shares.remove(folder) }
            } message: { folder in
                Text("Sceneo will forget \(folder.title), its sign-in and playback history. Files on the server stay where they are.")
            }
    }
}

private let violet = Cinema.lilac

struct GalleryTile: View {
    let title: String
    let icon: String?
    let url: URL
    var connection: NetworkConnection? = nil
    var revision = ""
    var favorite = false
    var poster = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.15, green: 0.13, blue: 0.21),
                                              Color(red: 0.08, green: 0.07, blue: 0.12)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .aspectRatio(0.76, contentMode: .fit)
                .overlay {
                    if let icon {
                        Image(systemName: icon).font(.system(size: 36, weight: .medium))
                            .foregroundStyle(violet)
                    } else {
                        Artwork(url: url, connection: connection, revision: revision, poster: poster)
                            .overlay(alignment: .bottomLeading) {
                                Image(systemName: "play.fill").font(.caption.bold())
                                    .foregroundStyle(.white).padding(9)
                                    .background(.black.opacity(0.65), in: Circle()).padding(8)
                            }
                    }
                }
                .modifier(ArtworkFrame(radius: 16))
                .overlay(alignment: .topTrailing) {
                    if favorite { Image(systemName: "heart.fill").font(.caption).foregroundStyle(Cinema.gold)
                        .padding(7).background(.black.opacity(0.65), in: Circle()).padding(7) }
                }
            Text(title).font(.system(.subheadline, design: .rounded, weight: .semibold)).lineLimit(2, reservesSpace: true)
                .foregroundStyle(.white).multilineTextAlignment(.leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct TilePositions: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

@MainActor private final class ScrollBookmark: ObservableObject {
    private var pending: Task<Void, Never>?
    private var last: (String, String, CGFloat)?
    func update(_ location: String, id: String, anchor: CGFloat) {
        last = (location, id, anchor)
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flush()
        }
    }
    func flush() {
        pending?.cancel()
        guard let (key, id, anchor) = last else { return }
        last = nil
        Task { await FolderCache.shared.remember(key, id: id, anchor: anchor) }
    }
}

struct OrderedGrid<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    let order: GridOrder
    let tile: (Item) -> Tile
    let motion: FolderMotion?
    let location: String?
    let preload: (([Item]) async -> Void)?
    private var letters: [String] { order.letters }
    private var offsets: [String: Int] { order.offsets }
    private var tiles: [GridOrder.Row] { order.rows }
    @StateObject private var bookmark = ScrollBookmark()
    @State private var first: Int?
    @State private var dragging: String?
    @State private var pinned: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width

    private var current: String {
        if let dragging { return dragging }
        if let pinned, offsets[pinned] != nil { return pinned }
        if let first, tiles.indices.contains(first) { return tiles[first].letter }
        return letters.first ?? ""
    }

    var body: some View {
        let count = typeSize.isAccessibilitySize ? 2 : (width == .regular ? 5 : 3)
        let columns = Array(repeating: GridItem(.flexible(minimum: 1), spacing: 12, alignment: .top), count: count)
        GeometryReader { viewport in
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                    ForEach(tiles.indices, id: \.self) { i in
                        tile(items[tiles[i].index]).background {
                            GeometryReader { frame in
                                Color.clear.preference(key: TilePositions.self, value: [i: frame.frame(in: .named("titleGrid"))])
                            }
                        }.id(i)
                    }
                }
                .padding(.leading, 16).padding(.trailing, 48).padding(.vertical, 14)
            }
            .scrollIndicators(.hidden)
            .coordinateSpace(name: "titleGrid")
            .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { _ in
                if pinned != nil { pinned = nil }
            })
            .onChange(of: letters) { _, _ in pinned = nil }
            .task(id: location) {
                if let origin = motion?.restore,
                   let row = tiles.firstIndex(where: { $0.title == origin.name && $0.letter == "⌑" }) {
                    proxy.scrollTo(row, anchor: UnitPoint(x: 0.5, y: origin.scrollAnchor))
                } else if let location, let saved = await FolderCache.shared.position(location), !Task.isCancelled {
                    let ids = tiles.map { String(describing: items[$0.index].id) }
                    if let row = await FolderCache.shared.find(saved.id, in: ids), !Task.isCancelled {
                        proxy.scrollTo(row, anchor: UnitPoint(x: 0.5, y: CGFloat(saved.anchor)))
                    }
                }
            }
            .onDisappear { bookmark.flush() }
            .task(id: (first ?? 0) / count) {
                guard let preload else { return }
                do { try await Task.sleep(for: .milliseconds(165)) } catch { return }
                let start = max(0, (first ?? 0) - count)
                let end = min(tiles.count, start + count * 7)
                if start < end { await preload(tiles[start..<end].map { items[$0.index] }) }
            }
            .onPreferenceChange(TilePositions.self) { frames in
                if let motion {
                    motion.observe(frames, titles: { i in
                        tiles.indices.contains(i) && tiles[i].letter == "⌑" ? tiles[i].title : nil
                    }, viewport: viewport.frame(in: .named(motion.space)))
                }
                let next = GridPosition.current(frames, height: viewport.size.height, count: tiles.count)
                if next != first { first = next }
                if let location, let next, tiles.indices.contains(next), let frame = frames[next] {
                    bookmark.update(location, id: String(describing: items[tiles[next].index].id),
                                    anchor: frame.minY / max(1, viewport.size.height - frame.height))
                }
            }
            .buttonStyle(.plain)
            .overlay(alignment: .trailing) {
                if !letters.isEmpty {
                    AlphabetRail(letters: letters, current: current, drag: $dragging) { letter in
                        guard let index = offsets[letter] else { return }
                        pinned = letter
                        proxy.scrollTo(index - index % count, anchor: .top)
                    }
                }
            }
            .overlay {
                if let dragging {
                    Text(dragging == "⌑" ? "Folders" : dragging).font(.largeTitle.bold()).foregroundStyle(violet)
                        .frame(minWidth: 72, minHeight: 72).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                        .allowsHitTesting(false)
                }
            }
        }
        }
        .background { NightBackdrop() }
    }
}

// Interpolate a single crest so intermediate letters lift even on a fast fling.
// The underlying gesture stays in a fixed column, independent of the offsets.
struct IndexWave: View, Animatable {
    let letters: [String]
    let step: CGFloat
    var focus: Double
    var animatableData: Double {
        get { focus }
        set { focus = newValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(letters.indices, id: \.self) { index in
                glyph(at: index)
            }
        }
        .frame(width: 42, alignment: .trailing)
    }

    private func glyph(at index: Int) -> some View {
        let distance = abs(Double(index) - focus)
        let lift = GridPosition.wave(distance)
        let strength = max(0, 1 - distance)
        let diameter = min(25, step * 1.18)
        return ZStack {
            Circle().fill(Cinema.gold)
                .frame(width: diameter, height: diameter)
                .shadow(color: Cinema.gold.opacity(0.34), radius: 5)
                .opacity(strength)
            Group {
                if letters[index] == "⌑" { Image(systemName: "folder.fill") }
                else { Text(letters[index]) }
            }
            .font(.system(size: min(11.5, step * 0.63), weight: .bold, design: .rounded))
            .foregroundStyle(distance < 0.5 ? Cinema.ink : (distance < 2 ? Cinema.silver : Cinema.lilac))
            .scaleEffect(1 + 0.12 * lift + 0.23 * strength)
        }
        .frame(width: 28, height: step)
        .offset(x: -18 * lift)
    }
}

private struct AlphabetRail: View {
    let letters: [String]
    let current: String
    @Binding var drag: String?
    let jump: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let step = min(22, max(1, (geometry.size.height - 12) / CGFloat(max(1, letters.count))))
            let index = letters.firstIndex(of: current) ?? 0
            IndexWave(letters: letters, step: step, focus: Double(index))
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.23, dampingFraction: 0.9),
                           value: index)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let i = min(letters.count - 1, max(0, Int(value.location.y / step)))
                    guard letters.indices.contains(i), drag != letters[i] else { return }
                    if !UserDefaults.standard.bool(forKey: "quietHaptics") { UISelectionFeedbackGenerator().selectionChanged() }
                    drag = letters[i]
                    jump(letters[i])
                }.onEnded { _ in drag = nil })
                .frame(maxHeight: .infinity)
        }
        .frame(width: 42)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Title index")
        .accessibilityValue(current == "⌑" ? "Folders" : current)
        .accessibilityAdjustableAction { direction in
            let i = letters.firstIndex(of: current) ?? 0
            jump(letters[min(letters.count - 1, max(0, i + (direction == .increment ? 1 : -1)))])
        }
    }
}
