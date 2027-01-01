import SwiftUI
import AVKit

// Metadata and the first preview share the same range loader and AVURLAsset.
struct PreviewMedia {
    let remote: NetworkStream?
    let asset: AVURLAsset

    init(_ url: URL, stream: NetworkStream?) {
        let source = stream?.previewStream()
        remote = source
        asset = source?.asset() ?? AVURLAsset(url: url)
    }

    func runtime() async -> Double? {
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }
}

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
    private var remaining = [PreviewSegment]()
    private(set) var clipNumber = 0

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
        remaining = []
        clipNumber = 0
        player?.pause()
        player = nil
        network?.cancel()
        network = nil
        muted = true
        selecting = false
        owner = nil
        message = ""
    }

    func start(_ url: URL, token: UUID, title: String, catalog: Catalog?, stream: NetworkStream? = nil, refresh: Bool = false, media: PreviewMedia? = nil, lightweight: Bool = false) {
        stop()
        owner = token
        message = "Selecting a scene…"
        selecting = true
        let source = media ?? PreviewMedia(url, stream: stream)
        let remote = source.remote
        network = remote
        analysis = Task { [weak self] in
            let asset = source.asset
            let id = remote?.mediaID ?? url.lastPathComponent
            let defaults = UserDefaults.standard
            let profile = AnalysisProfile(rawValue: defaults.string(forKey: "profile") ?? "") ?? .automatic
            let mode = profile.mode(for: title)
            let seconds = defaults.integer(forKey: "previewLength")
            let limit = [10, 20, 30].contains(seconds) ? seconds : 30
            let version = 2000 + mode * 100 + limit
            var segment: PreviewSegment?
            var clips = [PreviewSegment]()
            let montage = defaults.object(forKey: "threePartPreview") as? Bool ?? true
            if montage, let duration = await source.runtime() {
                clips = PreviewSegment.montage(duration: duration)
                segment = clips.first
            } else if !refresh { segment = try? catalog?.cached(id: id, version: version) }
            if segment == nil && !montage {
                segment = try? await Analyzer.best(in: asset, remote: lightweight || remote != nil, limit: Double(limit), mode: mode)
                if let segment, !Task.isCancelled {
                    try? catalog?.cache(segment, id: id, version: version)
                }
            }
            guard !Task.isCancelled, let self, self.owner == token else { return }
            self.selecting = false
            guard let segment else { self.message = "No preview available"; return }
            self.remaining = Array(clips.dropFirst())
            self.clipNumber = 1
            let item = AVPlayerItem(asset: asset)
            if remote != nil { item.preferredForwardBufferDuration = 2 }
            item.forwardPlaybackEndTime = CMTime(seconds: segment.start + segment.length, preferredTimescale: 600)
            let video = AVPlayer(playerItem: item)
            video.isMuted = true
            self.player = video
            self.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.advance(token, video) }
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

    private func advance(_ token: UUID, _ video: AVPlayer) async {
        guard player === video, owner == token, let item = video.currentItem else { return }
        guard !remaining.isEmpty else { finish(token, video, "Preview finished"); return }
        let next = remaining.removeFirst()
        item.forwardPlaybackEndTime = CMTime(seconds: next.start + next.length, preferredTimescale: 600)
        let ready = await video.seek(to: CMTime(seconds: next.start, preferredTimescale: 600),
                                     toleranceBefore: .zero, toleranceAfter: .zero)
        guard owner == token, player === video else { return }
        guard ready else { finish(token, video, "Preview unavailable"); return }
        clipNumber += 1
        video.play()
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
    var floating: FloatingPlayer? = nil
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        (view.layer as? AVPlayerLayer)?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        if let layer = view.layer as? AVPlayerLayer {
            if layer.player !== player { layer.player = player }
            floating?.attach(layer)
        }
    }
}

// One decoder per drag. Keep only the latest requested frame when the finger
// moves faster than the server can supply images.
@MainActor final class ScrubFrames: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var unavailable = false
    private var generator: AVAssetImageGenerator?
    private var remote: NetworkStream?
    private var job: Task<Void, Never>?
    private var wanted: Double?
    private var previous: Double?
    private var epoch = UUID()
    private let cache = NSCache<NSNumber, CGImage>()

    init() {
        cache.countLimit = 24
        cache.totalCostLimit = 6 * 1024 * 1024
    }

    func update(_ position: Double, duration: Double, url: URL, stream: NetworkStream?) {
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        let step = duration < 60 ? 0.2 : 0.5
        let target = max(0, min(duration - 0.05, (position / step).rounded() * step))
        guard target != previous else { return }
        previous = target
        unavailable = false
        if let hit = cache.object(forKey: NSNumber(value: target)) {
            wanted = nil
            image = hit
            return
        }
        wanted = target
        guard job == nil else { return }
        if generator == nil {
            remote = stream?.previewStream()
            let decoder = AVAssetImageGenerator(asset: remote?.asset() ?? AVURLAsset(url: url))
            decoder.appliesPreferredTrackTransform = true
            decoder.maximumSize = CGSize(width: 320, height: 180)
            let tolerance = CMTime(seconds: min(0.3, duration / 30), preferredTimescale: 600)
            decoder.requestedTimeToleranceBefore = tolerance
            decoder.requestedTimeToleranceAfter = tolerance
            generator = decoder
        }
        guard let generator else { return }
        let token = epoch
        job = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == token { job = nil } }
            while !Task.isCancelled && epoch == token {
                try? await Task.sleep(for: .milliseconds(stream == nil ? 16 : 48))
                guard !Task.isCancelled, epoch == token, let time = wanted else { break }
                wanted = nil
                let result = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                guard !Task.isCancelled, epoch == token else { break }
                if let frame = result?.image {
                    cache.setObject(frame, forKey: NSNumber(value: time), cost: frame.bytesPerRow * frame.height)
                    if previous == time || wanted != nil { image = frame }
                } else if previous == time {
                    image = nil
                    unavailable = true
                }
                if wanted == nil { break }
            }
        }
    }

    func stop() {
        epoch = UUID()
        job?.cancel()
        job = nil
        generator?.cancelAllCGImageGeneration()
        generator = nil
        remote?.cancel()
        remote = nil
        wanted = nil
        previous = nil
        image = nil
        unavailable = false
    }
}

struct FullPlayer: View {
    @StateObject private var frames = ScrubFrames()
    @State private var locked = false
    @State private var zoom: CGFloat = 1
    @State private var startZoom: CGFloat = 1
    @State private var loopStart: Double?
    @State private var loopEnd: Double?
    @State private var sleepUntil: Date?
    @State private var buffered = 0.0
    @State private var waiting = false
    @State private var waitingSince: Date?
    @EnvironmentObject var library: Library
    @Environment(\.scenePhase) var phase
    @StateObject private var session = FullPlayback()
    @AppStorage("audioLanguage") private var language = ""
    @AppStorage("showSkip") private var showSkip = true
    @Environment(\.showVideos) private var showVideos
    @AppStorage("frameControls") private var frameControls = true
    @AppStorage("seekEffects") private var seekEffects = true
    @State private var flash: Int = 0
    @State private var pulse = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                ForEach([Float(0.25), 0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3, 4], id: \.self) { value in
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
    let finished: () -> Void
    let useVLC: () -> Void
    let close: () -> Void
    @StateObject private var pip = FloatingPlayer()
    @AppStorage("screenLock") private var screenLock = false

    @AppStorage("fillScreen") private var fill = true
    @AppStorage("doubleTapSeek") private var doubleTap = true
    @AppStorage("hideDelay") private var hideDelay = 4
    @State private var visible = true
    @State private var playing = false
    @State private var elapsed = 0.0
    @State private var duration = 1.0
    @State private var scrubbing = false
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
        session.skip(by: Double(delta))
        if seekEffects {
            flash = delta
            pulse &+= 1
        }
        if let target = session.pendingPosition { elapsed = target }
        notice = (delta > 0 ? "+" : "") + "\(delta)s"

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
                .modifier(PlayerSwipes(width: proxy.size.width, level: { session.muted ? 0 : session.level },
                    change: { value in
                        if session.muted { session.toggleMute() }
                        session.setLevel(value)
                        notice = "Volume \(Int(value * 100))%"
                        interaction = Date()
                    }, close: close))
        }
    }

    private var transport: some View {
        HStack(spacing: frameControls && !playing ? 14 : 44) {
            if showSkip { skipButton(-skip) }
            if frameControls && !playing {
                Button("Previous frame", systemImage: "backward.frame.fill") { session.step(-1); interaction = Date() }
                    .labelStyle(.iconOnly).disabled(session.player.currentItem?.canStepBackward != true)
            }
            Button(action: toggle) {
                Image(systemName: session.finished ? "arrow.counterclockwise" : (playing ? "pause.fill" : "play.fill"))
                    .font(.title.bold()).frame(width: 68, height: 68)
                    .background(Cinema.velvet, in: Circle())
                    .overlay { Circle().stroke(.white.opacity(0.28)) }
            }.accessibilityLabel(session.finished ? "Replay" : (playing ? "Pause" : "Play"))
            if frameControls && !playing {
                Button("Next frame", systemImage: "forward.frame.fill") { session.step(1); interaction = Date() }
                    .labelStyle(.iconOnly).disabled(session.player.currentItem?.canStepForward != true)
            }
            if showSkip { skipButton(skip) }
        }.font(.title2.bold()).foregroundStyle(.white).shadow(radius: 5)
    }

    private func timeLabel(_ value: Double) -> Text {
        Text(Duration.seconds(value).formatted(.time(pattern: .hourMinuteSecond)))
    }

    private var floatingPreview: some View {
        VStack(spacing: 4) {
            ZStack {
                Color.black
                if let image = frames.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if frames.unavailable {
                    Image(systemName: "film").foregroundStyle(.secondary)
                } else { ProgressView() }
            }.frame(width: 144, height: 81).clipShape(RoundedRectangle(cornerRadius: 8))
            timeLabel(elapsed).font(.caption.bold().monospacedDigit())
        }
        .padding(5).background(.black.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(Cinema.beam, lineWidth: 1.5) }
        .shadow(radius: 10)
        .allowsHitTesting(false)
    }

    private var timeline: some View {
        HStack {
            timeLabel(elapsed)
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                let x = min(width, max(0, width * CGFloat(elapsed / duration)))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.24)).frame(height: 5)
                    Capsule().fill(.white.opacity(0.42)).frame(width: width * CGFloat(buffered), height: 5)
                    Capsule().fill(Cinema.beam).frame(width: x, height: 5)
                    Circle().fill(Cinema.gold).frame(width: 15, height: 15).offset(x: x - 7.5)
                }
                .frame(width: width, height: 36)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    scrubbing = true
                    interaction = Date()
                    elapsed = duration * Double(min(1, max(0, value.location.x / width)))
                    frames.update(elapsed, duration: duration, url: url, stream: stream)
                }.onEnded { value in
                    elapsed = duration * Double(min(1, max(0, value.location.x / width)))
                    frames.stop()
                    session.requestPosition(elapsed)
                    interaction = Date()
                    scrubbing = false
                })
                .overlay {
                    if scrubbing {
                        floatingPreview.position(x: min(max(x, 30), max(30, width - 30)), y: -54)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Playback position")
                .accessibilityValue(timeLabel(elapsed))
                .accessibilityAdjustableAction { direction in jump(direction == .increment ? skip : -skip) }
            }.frame(height: 36)
            timeLabel(duration)
        }.font(.caption.monospacedDigit()).padding(.horizontal).zIndex(2)
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            HStack {
                PlayerClose(close: close)
                if let showVideos { Button("Videos", systemImage: "rectangle.stack", action: showVideos).labelStyle(.iconOnly) }
                Text(movie.title).font(.system(.headline, design: .rounded)).lineLimit(1)
                Spacer()
                Menu {
                    if AVPictureInPictureController.isPictureInPictureSupported() && !screenLock {
                        Button(pip.active ? "Return to Sceneo" : "Picture in Picture", systemImage: "pip.enter") { pip.toggle() }
                    }
                    Button("Switch to VLC") { frames.stop(); pip.stop(); session.close(); useVLC() }
                    Button("Play from start") { Task { await session.seek(0) } }
                    Button("Lock controls", systemImage: "lock") { locked = true }
                    Button("Reset zoom") { zoom = 1; startZoom = 1; fill = false }
                    Menu("Sleep timer") {
                        ForEach([5, 15, 30, 45, 60], id: \.self) { minutes in
                            Button("\(minutes) minutes") { sleepUntil = Date().addingTimeInterval(Double(minutes * 60)) }
                        }
                        if let sleepUntil {
                            Button("Cancel timer · " + sleepUntil.formatted(date: .omitted, time: .shortened)) { self.sleepUntil = nil }
                        }
                    }
                    Button("Set loop start") { loopStart = elapsed; loopEnd = nil }
                    if let loopStart {
                        Button("End loop here") { loopEnd = elapsed }.disabled(elapsed < loopStart + 0.5)
                        Button("Clear A–B loop") { self.loopStart = nil; loopEnd = nil }
                    }
                    Button("Previous frame") { session.player.pause(); session.player.currentItem?.step(byCount: -1) }
                    Button("Next frame") { session.player.pause(); session.player.currentItem?.step(byCount: 1) }
                } label: {
                    Image(systemName: loopEnd != nil ? "repeat" : (sleepUntil == nil ? "ellipsis.circle" : "moon.fill"))
                        .frame(width: 44, height: 44)
                }.disabled(!session.ready).accessibilityLabel("Playback tools")
                Button(fill ? "Fit" : "Fill", systemImage: fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    fill.toggle()
                    interaction = Date()
                }.frame(minWidth: 58, minHeight: 44)
            }.padding(.horizontal, 10)
            Spacer()
            if session.ready {
                transport.opacity(scrubbing ? 0 : 1)
                Spacer()
                timeline
                controls
            }
        }
        .foregroundStyle(Cinema.silver)
        .background {
            LinearGradient(colors: [.black.opacity(0.85), .clear, .black.opacity(0.86)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false)
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PreviewSurface(player: session.player, fill: fill, floating: pip).scaleEffect(zoom)
                .ignoresSafeArea().allowsHitTesting(false)
            CaptionOverlay(captions: session.captions)
                .padding(.bottom, visible ? 76 : 0)
            if let failure = session.failure {
                ContentUnavailableView {
                    Label("Playback stopped", systemImage: "video.slash")
                } description: { Text(failure) } actions: {
                    if url.isFileURL { ShareLink(item: url) { Label("Open in another player", systemImage: "square.and.arrow.up") } }
                    Button("Play with VLC") { session.close(); useVLC() }
                    Button("Retry") { attempt += 1 }
                    Button("Close", action: close)
                }
            } else {
                if !locked {
                    gestures.ignoresSafeArea().simultaneousGesture(MagnifyGesture()
                        .onChanged { zoom = min(4, max(1, startZoom * $0.magnification)) }
                        .onEnded { _ in startZoom = zoom })
                }
                if !session.ready { ProgressView("Opening video…") }
                else if waiting && !scrubbing {
                    ProgressView(session.pendingPosition == nil ? "Buffering…" : "Seeking…")
                        .padding(10).background(.black.opacity(0.72), in: Capsule())
                        .offset(y: visible ? -72 : 0).allowsHitTesting(false)
                }
                if locked {
                    VStack {
                        HStack {
                            Spacer()
                            Button("Unlock", systemImage: "lock.open") { locked = false; visible = true; interaction = Date() }
                                .padding().background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                    }.padding()
                } else if visible || !session.ready || voiceOver { chrome }
                if flash != 0 && !reduceMotion {
                    HStack {
                        if flash > 0 { Spacer() }
                        Image(systemName: flash > 0 ? "forward.fill" : "backward.fill")
                            .font(.title).padding(30).background(Cinema.purple.opacity(0.6), in: Circle())
                        if flash < 0 { Spacer() }
                    }.padding(.horizontal, 36).allowsHitTesting(false)
                    .task(id: pulse) {
                        do { try await Task.sleep(for: .milliseconds(330)) } catch { return }
                        withAnimation(.easeOut(duration: 0.18)) { flash = 0 }
                    }
                    .transition(.scale.combined(with: .opacity))
                }
                if !notice.isEmpty {
                    Text(notice).allowsHitTesting(false).bold().padding(12).background(.ultraThinMaterial, in: Capsule())
                        .offset(y: -62).allowsHitTesting(false)
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: session.seekFailed) { _, failed in
            if failed { notice = "Couldn’t jump to that time"; interaction = Date() }
        }
        .task(id: session.ready) {
            guard session.ready else { return }
            interaction = Date()
            while !Task.isCancelled {
                let time = session.pendingPosition ?? session.player.currentTime().seconds
                if let sleepUntil, Date() >= sleepUntil {
                    self.sleepUntil = nil
                    session.player.pause()
                    locked = false
                }
                if let loopStart, let loopEnd, !scrubbing, session.pendingPosition == nil,
                   time >= loopEnd, session.player.rate > 0 { session.requestPosition(loopStart) }
                let stalled = session.player.timeControlStatus == .waitingToPlayAtSpecifiedRate || session.pendingPosition != nil
                if stalled && waitingSince == nil { waitingSince = Date() }
                if !stalled { waitingSince = nil }
                waiting = waitingSince.map { Date().timeIntervalSince($0) > 0.45 } ?? false
                if let total = session.duration, total.isFinite && total > 0 { duration = total }
                if !scrubbing && (visible || voiceOver) && time.isFinite {
                    elapsed = min(duration, max(0, time))
                    let ranges = session.player.currentItem?.loadedTimeRanges ?? []
                    let range = ranges.map { $0.timeRangeValue }.first { $0.start.seconds <= time && $0.end.seconds >= time }
                    buffered = min(1, max(0, (range?.end.seconds ?? time) / duration))
                }
                session.adjustBuffer()
                playing = session.player.rate != 0
                let idle = Date().timeIntervalSince(interaction)
                if idle > 0.85 && !notice.isEmpty { notice = "" }
                if session.finished || (!playing && session.player.timeControlStatus == .paused) { visible = true }
                if playing && visible && !waiting && !scrubbing && !naming && !audioOptions && !subtitleOptions && hideDelay > 0 && idle > Double(hideDelay) {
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
        .alert("Picture in Picture is unavailable for this video.", isPresented: $pip.error) { Button("OK") {} }
        .onChange(of: session.finished) { _, done in
            if done && !session.repeatOne && !pip.active { finished() }
        }
        .onDisappear { pip.stop(); frames.stop(); session.close() }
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

// Scope orientation to the fullscreen presentation, not a particular decoder.
@MainActor final class PlaybackOrientationDelegate: NSObject, UIApplicationDelegate {
    static weak var playerWindow: UIWindow?
    static var owner: UUID?

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations(for: window)
    }

    static func orientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        if let player = Self.playerWindow, window == nil || window === player { return .landscape }
        return .allButUpsideDown
    }

    static func request(_ mask: UIInterfaceOrientationMask, in window: UIWindow) {
        var controller = window.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
        // The fullscreen view also handles a window that stays in portrait.
        window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}

struct PlayerOrientation: UIViewRepresentable {
    final class Anchor: UIView {
        let token = UUID()
        var enabled = false
        weak var host: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            activate()
        }

        func activate() {
            guard enabled, let window, traitCollection.userInterfaceIdiom == .phone else { return }
            host = window
            PlaybackOrientationDelegate.owner = token
            PlaybackOrientationDelegate.playerWindow = window
            DispatchQueue.main.async { [weak self] in
                guard let self, PlaybackOrientationDelegate.owner == self.token, let host = self.host else { return }
                PlaybackOrientationDelegate.request(.landscape, in: host)
            }
        }

        func restore() {
            guard PlaybackOrientationDelegate.owner == token else { return }
            PlaybackOrientationDelegate.owner = nil
            PlaybackOrientationDelegate.playerWindow = nil
            guard let host else { return }
            DispatchQueue.main.async { [weak host] in
                guard let host, PlaybackOrientationDelegate.owner == nil else { return }
                let transition = host.rootViewController?.presentedViewController?.transitionCoordinator
                    ?? host.rootViewController?.transitionCoordinator
                if let transition, transition.animate(alongsideTransition: nil, completion: { [weak host] _ in
                    guard let host, PlaybackOrientationDelegate.owner == nil else { return }
                    PlaybackOrientationDelegate.request(.portrait, in: host)
                }) { return }
                PlaybackOrientationDelegate.request(.portrait, in: host)
            }
        }
    }

    let enabled: Bool
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {
        guard view.enabled != enabled else { return }
        view.enabled = enabled
        if enabled { view.activate() } else { view.restore() }
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.restore() }
}
