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
    var fill = false
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        (view.layer as? AVPlayerLayer)?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

struct FullPlayer: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) var phase
    @StateObject private var session = FullPlayback()
    @AppStorage("audioLanguage") private var language = ""
    @AppStorage("skipSeconds") private var skip = 15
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

    @AppStorage("fillScreen") private var fill = true
    @AppStorage("landscapePlayback") private var landscape = true
    @AppStorage("swipeVolume") private var swipeVolume = true
    @AppStorage("doubleTapSeek") private var doubleTap = true
    @AppStorage("hideDelay") private var hideDelay = 4
    @State private var visible = true
    @State private var playing = false
    @State private var elapsed = 0.0
    @State private var duration = 1.0
    @State private var scrubbing = false
    @State private var volumeStart: Float?
    @State private var notice = ""
    @State private var interaction = Date()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    @State private var lastToggle = Date.distantPast

    private func toggle() {
        guard Date().timeIntervalSince(lastToggle) > 0.32 else { return }
        lastToggle = Date()
        interaction = Date()
        if session.finished { Task { await session.replay() } }
        else if session.player.rate != 0 { session.player.pause() }
        else { session.player.play() }
    }

    private func jump(_ delta: Int) {
        interaction = Date()
        let target = session.player.currentTime().seconds + Double(delta)
        notice = (delta > 0 ? "+" : "") + "\(delta)s"
        Task { await session.seek(target) }
    }

    private var gestures: some View {
        GeometryReader { proxy in
            Color.clear.contentShape(Rectangle())
                .onTapGesture(count: 2, coordinateSpace: .local) { point in
                    guard doubleTap, session.ready else { visible.toggle(); interaction = Date(); return }
                    let x = point.x / max(1, proxy.size.width)
                    let offset = PlaybackPolicy.tapOffset(fraction: Double(x), interval: skip)
                    if offset != 0 { jump(offset) }
                    else { toggle(); visible = true }
                }
                .onTapGesture { visible.toggle(); interaction = Date() }
        }
    }

    private var transport: some View {
        HStack(spacing: 44) {
            skipButton(-skip)
            Button(action: toggle) {
                Image(systemName: session.finished ? "arrow.counterclockwise" : (playing ? "pause.fill" : "play.fill"))
                    .font(.title.bold()).frame(width: 68, height: 68)
                    .background(.indigo.opacity(0.87), in: Circle())
            }.accessibilityLabel(session.finished ? "Replay" : (playing ? "Pause" : "Play"))
            skipButton(skip)
        }.font(.title2.bold()).foregroundStyle(.white).shadow(radius: 5)
    }

    private var timeline: some View {
        HStack {
            Text(Duration.seconds(elapsed).formatted(.time(pattern: .hourMinuteSecond)))
            Slider(value: $elapsed, in: 0...duration) { editing in
                interaction = Date()
                if editing { scrubbing = true }
                else { Task { await session.seek(elapsed); scrubbing = false } }
            }.accessibilityLabel("Playback position")
            Text(Duration.seconds(duration).formatted(.time(pattern: .hourMinuteSecond)))
        }.font(.caption.monospacedDigit()).padding(.horizontal)
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).frame(width: 44, height: 44)
                Text(movie.title).font(.headline).lineLimit(1)
                Spacer()
                Button("From start") { Task { await session.seek(0) } }.font(.caption)
                Button(fill ? "Fit" : "Fill", systemImage: fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    fill.toggle()
                    interaction = Date()
                }.frame(minWidth: 58, minHeight: 44)
            }.padding(.horizontal, 10)
            Spacer()
            if session.ready {
                transport
                Spacer()
                timeline
                controls
            }
        }
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [.black.opacity(0.85), .clear, .black.opacity(0.86)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false)
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PreviewSurface(player: session.player, fill: fill)
                .ignoresSafeArea().allowsHitTesting(false)
            CaptionOverlay(captions: session.captions)
                .padding(.bottom, visible ? 76 : 0)
            if let failure = session.failure {
                ContentUnavailableView {
                    Label("Playback stopped", systemImage: "video.slash")
                } description: { Text(failure) } actions: {
                    Button("Retry") { attempt += 1 }
                    Button("Close") { dismiss() }
                }
            } else {
                gestures.ignoresSafeArea()
                if !session.ready { ProgressView("Opening video…") }
                if visible || !session.ready || voiceOver { chrome }
                if !notice.isEmpty {
                    Text(notice).bold().padding(12).background(.ultraThinMaterial, in: Capsule())
                        .offset(y: -62).allowsHitTesting(false)
                }
            }
        }
        .background(PlayerOrientation(enabled: landscape))
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { value in
            let delta = value.translation
            guard swipeVolume, !scrubbing, abs(delta.height) > abs(delta.width) else { return }
            if volumeStart == nil { volumeStart = session.muted ? 0 : session.level }
            if session.muted { session.toggleMute() }
            session.setLevel((volumeStart ?? 0) - Float(delta.height / 240))
            notice = "Volume \(Int(session.level * 100))%"
            interaction = Date()
        }.onEnded { _ in volumeStart = nil })
        .task(id: session.ready) {
            guard session.ready else { return }
            interaction = Date()
            while !Task.isCancelled {
                let time = session.player.currentTime().seconds
                if let total = session.duration, total.isFinite && total > 0 { duration = total }
                if !scrubbing && time.isFinite { elapsed = min(duration, max(0, time)) }
                playing = session.player.rate != 0
                let idle = Date().timeIntervalSince(interaction)
                if idle > 0.85 && !notice.isEmpty { notice = "" }
                if session.finished || (!playing && session.player.timeControlStatus == .paused) { visible = true }
                if playing && visible && !scrubbing && !naming && !audioOptions && !subtitleOptions && hideDelay > 0 && idle > Double(hideDelay) {
                    visible = false
                }
                try? await Task.sleep(for: .milliseconds(250))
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
            jump(amount)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: amount < 0 ? "gobackward" : "goforward")
                Text(String(abs(amount)) + "s").font(.caption.bold())
            }.frame(width: 56, height: 56).background(.black.opacity(0.55), in: Circle())
        }.accessibilityLabel("\(amount < 0 ? "Back" : "Forward") \(abs(amount)) seconds")
    }
}

struct PlayerOrientation: UIViewRepresentable {
    final class Anchor: UIView {
        var enabled = false
        weak var scene: UIWindowScene?
        var previous = UIInterfaceOrientationMask.portrait
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard enabled, scene == nil, let current = window?.windowScene,
                  traitCollection.userInterfaceIdiom == .phone else { return }
            scene = current
            previous = current.interfaceOrientation.isLandscape ? .landscape : .portrait
            DispatchQueue.main.async { [weak self] in
                self?.scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            }
        }
    }
    let enabled: Bool
    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.enabled = enabled
        return view
    }
    func updateUIView(_ view: Anchor, context: Context) {}
    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.scene?.requestGeometryUpdate(.iOS(interfaceOrientations: view.previous)) { _ in }
        view.scene = nil
    }
}
