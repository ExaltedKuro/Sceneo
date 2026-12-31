import SwiftUI
import AVFoundation

// Serialize extraction and skip rows that scrolled away while waiting.
private actor Stills {
    static let shared = Stills()
    private let cache = NSCache<NSURL, CGImage>()
    private var busy = false

    init() {
        cache.totalCostLimit = 12 * 1024 * 1024
        cache.countLimit = 72
    }

    func frame(_ url: URL) async -> CGImage? {
        guard url.isFileURL else { return nil }
        while busy && !Task.isCancelled {
            if let hit = cache.object(forKey: url as NSURL) { return hit }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard !Task.isCancelled else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        busy = true
        defer { busy = false }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.appliesPreferredTrackTransform = true
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        let time = CMTime(seconds: duration.isFinite ? min(8, max(0, duration * 0.2)) : 0, preferredTimescale: 600)
        guard !Task.isCancelled, let image = try? await generator.image(at: time).image else { return nil }
        cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }
}

struct Artwork: View {
    let url: URL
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
                let image = await Stills.shared.frame(url)
                if !Task.isCancelled { still = image }
            }
    }
}

struct SpotlightCard: View {
    let movie: Movie
    let url: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Spacer(minLength: 84)
            Label(movie.position > 0 ? "Continue watching" : "Recently added",
                  systemImage: "play.circle.fill").font(.subheadline.weight(.semibold))
            Text(movie.title).font(.title.bold()).lineLimit(2)
            if movie.position > 0 {
                Text(Duration.seconds(movie.position).formatted(.time(pattern: .hourMinuteSecond)))
                    .font(.caption.monospacedDigit())
            }
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .bottomLeading)
        .background {
            Artwork(url: url).overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.92)], startPoint: .top, endPoint: .bottom)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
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
