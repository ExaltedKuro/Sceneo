import SwiftUI
import AVKit

enum Analyzer {
    static func best(in asset: AVURLAsset, remote: Bool, limit: Double, mode: Int) async throws -> PreviewSegment? {
        let duration = try await asset.load(.duration)
        // A single continuous read avoids seeking across a remote movie for analysis.
        if remote { return PreviewSegment.candidates(duration: duration.seconds, limit: limit).first }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        var best: PreviewSegment?
        var high = -Double.infinity
        for segment in PreviewSegment.candidates(duration: duration.seconds, limit: limit) {
            var samples = [[UInt8]]()
            for fraction in [0.1, 0.35, 0.65, 0.9] {
                try Task.checkCancellation()
                let time = CMTime(seconds: segment.start + fraction * segment.length, preferredTimescale: 600)
                if let result = try? await generator.image(at: time), let pixels = grayscale(result.image) {
                    samples.append(pixels)
                }
            }
            if let score = PreviewSegment.score(samples, mode: mode), score > high {
                high = score
                best = segment
            }
        }
        return best
    }

    private static func grayscale(_ image: CGImage) -> [UInt8]? {
        guard let context = CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 576))
    }
}

@MainActor final class Preview: ObservableObject {
    @Published private(set) var owner: UUID?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var muted = true
    @Published private(set) var selecting = false
    @Published private(set) var message = ""
    private var network: NetworkStream?
    private var analysis: Task<Void, Never>?
    private var status: NSKeyValueObservation?
    private var end: NSObjectProtocol?

    func toggleMute(_ token: UUID) {
        guard owner == token, let player else { return }
        muted.toggle()
        player.isMuted = muted
    }

    func stop(_ token: UUID? = nil) {
        guard token == nil || token == owner else { return }
        analysis?.cancel()
        analysis = nil
        status = nil
        if let end { NotificationCenter.default.removeObserver(end) }
        end = nil
        player?.pause()
        player = nil
        network?.cancel()
        network = nil
        muted = true
        selecting = false
        owner = nil
        message = ""
    }

    func start(_ url: URL, token: UUID, title: String, catalog: Catalog?, stream: NetworkStream? = nil, refresh: Bool = false) {
        stop()
        owner = token
        message = "Selecting a scene…"
        selecting = true
        let remote = stream?.previewStream()
        network = remote
        analysis = Task { [weak self] in
            let asset = remote?.asset() ?? AVURLAsset(url: url)
            let id = remote?.mediaID ?? url.lastPathComponent
            let defaults = UserDefaults.standard
            let profile = AnalysisProfile(rawValue: defaults.string(forKey: "profile") ?? "") ?? .automatic
            let mode = profile.mode(for: title)
            let seconds = defaults.integer(forKey: "previewLength")
            let limit = [10, 20, 30, 60].contains(seconds) ? seconds : 20
            let version = 2000 + mode * 100 + limit
            var segment: PreviewSegment?
            if !refresh { segment = try? catalog?.cached(id: id, version: version) }
            if segment == nil {
                segment = try? await Analyzer.best(in: asset, remote: remote != nil, limit: Double(limit), mode: mode)
                if let segment, !Task.isCancelled {
                    try? catalog?.cache(segment, id: id, version: version)
                }
            }
            guard !Task.isCancelled, let self, self.owner == token else { return }
            self.selecting = false
            guard let segment else { self.message = "No preview available"; return }
            let item = AVPlayerItem(asset: asset)
            if remote != nil { item.preferredForwardBufferDuration = 2 }
            item.forwardPlaybackEndTime = CMTime(seconds: segment.start + segment.length, preferredTimescale: 600)
            let video = AVPlayer(playerItem: item)
            video.isMuted = true
            self.player = video
            self.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.finish(token, video, "Preview finished") }
            }
            self.status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                if item.status == .failed {
                    Task { @MainActor in self?.finish(token, video, "Preview unavailable") }
                }
            }
            let ready = await video.seek(to: CMTime(seconds: segment.start, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.player === video else { return }
            if ready { video.play() } else { self.finish(token, video, "Preview unavailable") }
        }
    }

    private func finish(_ token: UUID, _ video: AVPlayer, _ text: String) {
        guard owner == token, player === video else { return }
        stop(token)
        owner = token
        message = text
    }
}

struct PreviewSurface: UIViewRepresentable {
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    let player: AVPlayer
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

struct FullPlayer: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) var phase
    @StateObject private var session = FullPlayback()
    @AppStorage("audioLanguage") private var language = ""
    @AppStorage("skipSeconds") private var skip = 10
    @State private var attempt = 0
    @State private var audioOptions = false
    @State private var subtitleOptions = false
    @AppStorage("subtitleLanguage") private var subtitleLanguage = ""
    @State private var marks = [Bookmark]()
    @State private var naming = false
    @State private var label = ""
    @State private var seconds = 0.0
    @State private var markError = false

    private func refreshMarks() {
        do { marks = try library.catalog?.bookmarks(movie.id) ?? [] }
        catch { markError = true }
    }

    private var controls: some View {
        HStack(spacing: 15) {
            Menu {
                ForEach([Float(0.5), 1, 1.25, 1.5, 2], id: \.self) { value in
                    Button("\(value.formatted())×") {
                        session.setSpeed(value)
                    }
                }
            } label: { Text("\(session.speed.formatted())×") }.accessibilityLabel("Playback speed")
            Spacer()
            Button { audioOptions = true } label: {
                Label("Audio options", systemImage: session.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }.labelStyle(.iconOnly)
            Button { subtitleOptions = true } label: {
                Label("Subtitles", systemImage: "captions.bubble")
            }.labelStyle(.iconOnly)
            Button { session.repeatOne.toggle() } label: {
                Image(systemName: session.repeatOne ? "repeat.1.circle.fill" : "repeat.1")
            }.accessibilityLabel("Repeat video").accessibilityValue(session.repeatOne ? "On" : "Off")
            Spacer()
            Button {
                let time = session.player.currentTime().seconds
                guard time.isFinite && time >= 0 else { return }
                seconds = time
                label = ""
                naming = true
            } label: { Label("Bookmark", systemImage: "bookmark").labelStyle(.iconOnly) }
            Menu {
                ForEach(marks) { mark in
                    Menu(mark.title + " · " + Duration.seconds(mark.seconds).formatted(.time(pattern: .hourMinuteSecond))) {
                        Button("Jump here") { Task { await session.seek(mark.seconds) } }
                        Button("Remove", role: .destructive) {
                            do {
                                try library.catalog?.removeBookmark(mark.id, movie: movie.id)
                                refreshMarks()
                            } catch { markError = true }
                        }
                    }
                }
            } label: { Label("Bookmarks", systemImage: "list.bullet") }
                .labelStyle(.iconOnly).disabled(marks.isEmpty)
        }
        .disabled(!session.ready).padding()
        .alert("New bookmark", isPresented: $naming) {
            TextField("Scene title", text: $label)
            Button("Save") {
                do {
                    try library.catalog?.bookmark(movie.id, at: seconds, title: label.isEmpty ? "Scene" : label)
                    refreshMarks()
                } catch { markError = true }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Could not access bookmarks", isPresented: $markError) { Button("OK") {} }
    }
    let movie: Movie
    let url: URL
    var stream: NetworkStream? = nil

    var body: some View {
        VStack {
            HStack {
                Text(movie.title).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }
            }.padding()
            if let failure = session.failure {
                ContentUnavailableView {
                    Label("Playback stopped", systemImage: "video.slash")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { attempt += 1 }
                }
            } else {
                VideoPlayer(player: session.player) {
                    CaptionOverlay(captions: session.captions)
                }
                    .overlay { if !session.ready { ProgressView("Opening video…") } }
                HStack(spacing: 36) {
                    skipButton(-skip)
                    if session.finished {
                        Button("Replay") { Task { await session.replay() } }
                    } else {
                        Button("From start") { Task { await session.seek(0) } }
                    }
                    skipButton(skip)
                }.disabled(!session.ready)
                controls
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $subtitleOptions) {
            CaptionSettings(captions: session.captions, session: session)
        }
        .sheet(isPresented: $audioOptions) {
            NavigationStack {
                Form {
                    Section("Player volume") {
                        Toggle("Mute", isOn: Binding(get: { session.muted }, set: {
                            if $0 != session.muted { session.toggleMute() }
                        }))
                        Slider(value: Binding(get: { session.level }, set: session.setLevel), in: 0...1)
                            .accessibilityLabel("Player volume")
                            .disabled(session.muted)
                    }
                    Section("Audio track") {
                        if session.tracks.isEmpty {
                            Text("No selectable audio tracks").foregroundStyle(.secondary)
                        }
                        ForEach(session.tracks.indices, id: \.self) { index in
                            Button { session.choose(index) } label: {
                                HStack {
                                    Text(session.tracks[index])
                                    Spacer()
                                    if session.selected == index { Image(systemName: "checkmark") }
                                }
                            }.accessibilityAddTraits(session.selected == index ? .isSelected : [])
                        }
                    }
                }
                .navigationTitle("Audio")
                .toolbar { Button("Done") { audioOptions = false } }
            }.presentationDetents([.medium, .large])
        }
        .task(id: attempt) {
            refreshMarks()
            let latest = library.movies.first { $0.id == movie.id } ?? movie
            await session.open(latest, url: url, library: library, language: language,
                               subtitleLanguage: subtitleLanguage, stream: stream)
        }
        .task(id: session.ready) {
            guard session.ready else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                if session.player.rate > 0 { session.checkpoint() }
            }
        }
        .onChange(of: phase) { _, value in if value != .active { session.checkpoint() } }
        .onDisappear { session.close() }
    }

    private func skipButton(_ amount: Int) -> some View {
        Button {
            let target = session.player.currentTime().seconds + Double(amount)
            Task { await session.seek(target) }
        } label: {
            Label("\(abs(amount))s", systemImage: amount < 0 ? "gobackward" : "goforward")
        }.accessibilityLabel("\(amount < 0 ? "Back" : "Forward") \(abs(amount)) seconds")
    }
}
