import SwiftUI
import AVFoundation

struct WatchedVideo: Codable, Identifiable, Equatable {
    let id: UUID
    let movieID: String
    let title: String
    let shareID: UUID?
    let remote: URL?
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
            for old in items where !next.contains(old) && old.remote != nil {
                try? FileManager.default.removeItem(at: old.poster)
            }
            items = next
            failure = false
        } catch { failure = true }
    }

    func remove(share: UUID? = nil, local: String? = nil) {
        replace(items.filter { share != nil ? $0.shareID != share : ($0.shareID != nil || $0.movieID != local) })
    }

    func savePoster(_ data: Data, for video: WatchedVideo) {
        guard items.contains(video), !FileManager.default.fileExists(atPath: video.poster.path) else { return }
        try? data.write(to: video.poster, options: [.atomic, .completeFileProtection])
        objectWillChange.send()
    }

    func record(_ movie: Movie, share: UUID?, remote: URL?, stream: NetworkStream? = nil) {
        let previous = items.first { $0.shareID == share && $0.movieID == movie.id }
        let video = previous ?? WatchedVideo(id: UUID(), movieID: movie.id, title: movie.title,
                                             shareID: share, remote: remote)
        if items.first != video {
            replace([video] + Array(items.filter { $0.id != video.id }.prefix(19)))
        }
        guard let stream, let remote, !FileManager.default.fileExists(atPath: video.poster.path) else { return }
        Task {
            guard let data = await Stills.shared.poster(remote, stream: stream),
                  items.contains(video) else { return }
            savePoster(data, for: video)
        }
    }
}

struct WatchShelf: View {
    @ObservedObject var history: WatchHistory
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    let open: (WatchedVideo) -> Void
    let browse: () -> Void
    @State private var focused: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Recently watched").font(.title2.bold()).padding(.horizontal, 20)
                if history.failure { Text("Unable to load or save watch history.").padding(.horizontal) }
                if history.items.isEmpty {
                    ContentUnavailableView {
                        Label("Your watch history", systemImage: "play.rectangle.on.rectangle")
                    } description: {
                        Text("Play a video to see it here. Sceneo remembers your last 20 videos.")
                    } actions: {
                        Button("Browse Library", action: browse).buttonStyle(.borderedProminent)
                    }
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 14) {
                            ForEach(history.items) { video in
                                if let shareID = video.shareID, let folder = shares.items.first(where: { $0.id == shareID }) {
                                    Button { open(video) } label: {
                                        card(video, image: video.poster, source: folder.title)
                                    }
                                } else if video.shareID == nil, let movie = library.movies.first(where: { $0.id == video.movieID }) {
                                    NavigationLink { Details(id: movie.id) } label: {
                                        card(video, image: library.url(movie), source: "On device")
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
                    .onChange(of: history.items.first?.id) { _, value in focused = value }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical)
        }
    }

    private func card(_ video: WatchedVideo, image: URL, source: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Artwork(url: image, poster: video.remote != nil)
                .id(video.remote == nil || FileManager.default.fileExists(atPath: image.path))
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .bottomLeading) {
                    Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                        .shadow(radius: 5).padding(14)
                }.clipShape(RoundedRectangle(cornerRadius: 18))
            Text(video.title).font(.title3.bold()).lineLimit(2, reservesSpace: true)
            Label(source, systemImage: video.remote == nil ? "internaldrive" : "network")
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        .containerRelativeFrame(.horizontal) { width, _ in min(600, width * 0.9) }
    }
}

actor Stills {
    static let shared = Stills()
    private let cache = NSCache<NSString, CGImage>()
    private var busy = false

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
               poster: Bool = false) async -> CGImage? {
        if poster { return UIImage(contentsOfFile: url.path)?.cgImage }
        while busy && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(80)) }
        guard !Task.isCancelled else { return nil }
        busy = true
        defer { busy = false }
        let remote: NetworkStream?
        if let stream { remote = stream.previewStream() }
        else if let connection { remote = try? await connection.open(url) }
        else { remote = nil }
        guard !Task.isCancelled, url.isFileURL || remote != nil else { return nil }
        let key = (remote?.mediaID ?? url.absoluteString) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let asset = remote?.asset() ?? AVURLAsset(url: url)
        defer { if let remote { Task { @MainActor in remote.cancel() } } }
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 720, height: 405)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: min(0.3, duration * 0.03), preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        for fraction in [0.5, 0.58, 0.42, 0.66, 0.34] {
            guard !Task.isCancelled else { return nil }
            let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image, Self.usable(image) else { continue }
            cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
            return image
        }
        return nil
    }
}

struct Artwork: View {
    let url: URL
    var connection: NetworkConnection? = nil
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
            .task(id: url) {
                still = nil
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                let image = await Stills.shared.frame(url, connection: connection, poster: poster)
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
                            .font(.title2).foregroundStyle(.indigo)
                            .frame(width: 48, height: 48)
                            .background(.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.title).font(.headline).foregroundStyle(.primary)
                            Text("SMB · \(folder.root.host ?? "Server")").font(.caption).foregroundStyle(.secondary)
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
