import SwiftUI
import AVKit
import MediaPlayer
import VLCKit

@MainActor final class FloatingPlayer: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    private var controller: AVPictureInPictureController?
    private weak var layer: AVPlayerLayer?
    @Published var active = false
    @Published var error = false

    func toggle() {
        guard let controller else { error = true; return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        else if controller.isPictureInPicturePossible { controller.startPictureInPicture() }
        else { error = true }
    }

    func attach(_ video: AVPlayerLayer) {
        guard layer !== video, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        layer = video
        controller = AVPictureInPictureController(playerLayer: video)
        controller?.delegate = self
    }

    func stop() { controller?.stopPictureInPicture() }
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) { active = true }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) { active = false }
    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        self.error = true
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        completion(layer != nil)
    }
}

struct PlayItem {
    let movie: Movie
    let library: Library
    let url: URL
    var stream: NetworkStream? = nil
    var playlistKey: URL? = nil
    var access: CloudAccess? = nil
}

struct PlayQueue {
    private(set) var urls: [URL]
    var titles = [URL: String]()
    var artwork = [URL: URL]()
    var poster: ((URL) -> URL?)? = nil
    var makePreview: (@MainActor (URL) async -> CGImage?)? = nil
    var directoryRoot: URL?
    var entries = [URL: NetworkEntry]()
    let load: @MainActor (URL) async throws -> PlayItem

    init(_ urls: [URL], load: @escaping @MainActor (URL) async throws -> PlayItem) {
        self.urls = Set(urls).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        self.load = load
    }

    @MainActor static func playlist(_ videos: [LibraryVideo], library: Library, shares: SharedFolders,
                                   cloud: CloudStore, index: MediaIndex) -> PlayQueue {
        let urls = videos.indices.map { URL(string: "sceneo-list://item/\($0)")! }
        var queue = PlayQueue([]) { key in
            guard let i = Int(key.lastPathComponent), videos.indices.contains(i) else { throw NetworkProblem.changed }
            let video = videos[i]
            if let movie = video.movie {
                guard let current = library.movies.first(where: { $0.id == movie.id }) else { throw NetworkProblem.changed }
                return PlayItem(movie: current, library: library, url: library.url(current), playlistKey: key)
            }
            guard let row = video.path else { throw NetworkProblem.changed }
            if let share = video.folder, shares.items.contains(share) {
                let server: NetworkConnection
                if let connected = index.server(share.id) { server = connected }
                else {
                    let login = await shares.login(share)
                    if share.needsLogin && login == nil { throw NetworkProblem.permission }
                    server = try NetworkConnection(address: share.root.absoluteString, kind: share.kind,
                                                   user: login?.user ?? "", password: login?.password ?? "")
                    try await server.connect(encrypted: share.encrypted)
                    index.opened(share, server: server)
                }
                let stream = try await server.open(row.url(in: share.root))
                let db = Library(share: share)
                let movie = try db.networkMovie(id: stream.mediaID, title: stream.title)
                return PlayItem(movie: movie, library: db, url: stream.playbackURL, stream: stream, playlistKey: key)
            }
            guard let link = video.link, cloud.links.contains(link) else { throw NetworkProblem.permission }
            let (grant, _) = try await Task.detached { try CloudAccess.restore(link) }.value
            let url = try row.url(in: grant.root)
            let id = try await Task.detached { try grant.prepare(url) }.value
            let db = Library(cloud: link)
            db.cloudItem = row
            let movie = try db.networkMovie(id: id, title: video.title)
            return PlayItem(movie: movie, library: db, url: url, playlistKey: key, access: grant)
        }
        queue.urls = urls
        for (key, video) in zip(urls, videos) {
            queue.titles[key] = video.title
            if let movie = video.movie { queue.artwork[key] = library.url(movie) }
            if video.link != nil { queue.artwork[key] = video.path?.artwork }
        }
        return queue
    }

    func following(_ url: URL) -> URL? {
        guard let i = urls.firstIndex(of: url), i + 1 < urls.count else { return nil }
        return urls[i + 1]
    }

    @MainActor static func device(_ library: Library, order: [Int]? = nil) -> PlayQueue {
        let movies = order?.map { library.movies[$0] } ?? library.movies.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        var queue = PlayQueue([]) { url in
            guard let movie = library.movies.first(where: { $0.id == url.lastPathComponent }) else { throw NetworkProblem.changed }
            return PlayItem(movie: movie, library: library, url: url)
        }
        queue.urls = movies.map { library.url($0) }
        for movie in movies { queue.titles[library.url(movie)] = movie.title }
        return queue
    }
}

struct PlayerClose: View {
    let close: () -> Void
    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark").font(.headline.bold()).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(.black.opacity(0.58), in: Circle())
                .overlay { Circle().stroke(Cinema.silver.opacity(0.36)) }
                .frame(width: 54, height: 52).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Close video")
    }
}

// Route explicit drags through the system volume control. AVAudioSession's
// outputVolume is read-only and follows hardware buttons and route changes.
@MainActor final class DeviceVolume: ObservableObject {
    let control = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 180, height: 36))
    @Published private(set) var showing = false
    @Published private(set) var value = AVAudioSession.sharedInstance().outputVolume
    private var observation: NSKeyValueObservation?
    private var hide: Task<Void, Never>?
    private var slider: UISlider? { control.subviews.compactMap { $0 as? UISlider }.first }
    init() {
        control.showsVolumeSlider = true
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let current = change.newValue else { return }
            Task { @MainActor in
                self?.value = current
                self?.reveal()
            }
        }
    }
    private func reveal() {
        showing = true
        hide?.cancel()
        hide = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1150)) } catch { return }
            self?.showing = false
        }
    }
    func adjust(_ target: Float) {
        reveal()
        guard let slider, slider.isEnabled else { return }
        slider.setValue(min(1, max(0, target)), animated: false)
        slider.sendActions(for: .valueChanged)
    }
    func commit() { slider?.sendActions(for: .touchUpInside) }
}

struct SystemVolumeControl: UIViewRepresentable {
    let control: MPVolumeView
    func makeUIView(context: Context) -> MPVolumeView { control }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// Attach to the empty video surface, behind the timeline, buttons and menus.
struct PlayerSwipes: ViewModifier {
    let width: CGFloat
    @StateObject private var device = DeviceVolume()
    let unmute: () -> Void
    let close: () -> Void
    @Environment(\.showVideos) private var showVideos
    @AppStorage("swipeVolume") private var volume = true
    @AppStorage("swipeDismiss") private var exit = true
    @GestureState private var initial: Float?
    @AppStorage("brightnessGesture") private var brightness = false
    @GestureState private var initialBrightness: CGFloat?
    @State private var levelText = ""
    private func center(_ x: CGFloat) -> Bool {
        brightness && x > width * 0.28 && x < width * 0.43
    }

    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 14)
            .updating($initial) { _, value, _ in if value == nil { value = AVAudioSession.sharedInstance().outputVolume } }
            .updating($initialBrightness) { _, value, _ in if value == nil { value = UIScreen.main.brightness } }
            .onChanged { event in
                let delta = event.translation
                if center(event.startLocation.x), abs(delta.height) > abs(delta.width) * 1.3 {
                    let next = min(1, max(0.02, (initialBrightness ?? UIScreen.main.brightness) - delta.height / 300))
                    UIScreen.main.brightness = next
                    levelText = "\(Int(next * 100))%"
                    return
                }
                guard volume, event.startLocation.x < (brightness ? width * 0.28 : width / 2), abs(delta.height) > abs(delta.width) * 1.3 else { return }
                unmute()
                device.adjust((initial ?? AVAudioSession.sharedInstance().outputVolume) - Float(delta.height / 260))
            }.onEnded { event in
                levelText = ""
                if volume && event.startLocation.x < (brightness ? width * 0.28 : width / 2), abs(event.translation.height) > abs(event.translation.width) * 1.3 { device.commit() }
                if event.startLocation.x >= (brightness ? width * 0.43 : width / 2),
                   PlaybackPolicy.queueSwipe(dx: event.translation.width, dy: event.translation.height) { showVideos?(); return }
                if exit && !center(event.startLocation.x) && PlaybackPolicy.dismissSwipe(start: event.startLocation.x, width: width,
                    dx: event.translation.width, dy: event.translation.height) { close() }
            })
            .overlay(alignment: .top) {
                HStack {
                    Image(systemName: device.value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    SystemVolumeControl(control: device.control).frame(width: 180, height: 36)
                    Text("\(Int((device.value * 100).rounded()))%").font(.caption.monospacedDigit())
                }.padding(.horizontal, 12).background(.regularMaterial, in: Capsule())
                    .offset(y: 58).opacity(device.showing ? 1 : 0)
                    .allowsHitTesting(device.showing).accessibilityHidden(!device.showing)
            }
            .overlay {
                if !levelText.isEmpty {
                    Label(levelText, systemImage: "sun.max.fill").padding().background(.thinMaterial, in: Capsule())
                        .offset(y: -64).allowsHitTesting(false)
                }
            }
    }
}

struct FullscreenOrientation: ViewModifier {
    @AppStorage("landscapePlayback") private var landscape = true

    func body(content: Content) -> some View {
        if landscape && UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { proxy in
                // If the system keeps portrait geometry, lay out the entire
                // player sideways, including its captions and gesture surfaces.
                let size = proxy.size
                let sideways = size.height > size.width
                content
                    .frame(width: max(size.width, size.height), height: min(size.width, size.height))
                    .rotationEffect(.degrees(sideways ? 90 : 0))
                    .position(x: size.width / 2, y: size.height / 2)
            }
            .background(Color.black.ignoresSafeArea())
            .background(PlayerOrientation(enabled: true))
        } else {
            content
        }
    }
}

struct Screening: View {
    @State var item: PlayItem
    let queue: PlayQueue?
    @Binding var presented: Bool
    private func close() { request = nil; presented = false }
    init(item: PlayItem, queue: PlayQueue?, presented: Binding<Bool>) {
        self._presented = presented
        self._item = State(initialValue: item)
        self.queue = queue
    }
    @AppStorage("autoplayNext") private var autoplay = false
    @State private var originalBrightness: CGFloat?
    @State private var request: URL?
    @State private var automaticAdvance = false
    @State private var showingVideos = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func showTray(_ enabled: Bool) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) { showingVideos = enabled }
    }
    @State private var failed = false
    @State private var compatibility = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let current = item.playlistKey ?? item.stream?.source ?? item.url
        let next = queue?.following(current)
        let reveal: (() -> Void)? = (queue?.urls.count ?? 0) > 1 ? { showTray(true) } : nil
        let finished: () -> Void = {
            if (autoplay || item.playlistKey != nil), let next, phase == .active,
               !showingVideos, request == nil { automaticAdvance = true; request = next }
        }
        ZStack {
            if compatibility {
                CompatibilityPlayer(item: item, finished: finished, close: close) { compatibility = false }
            } else {
                FullPlayer(movie: item.movie, url: item.url, stream: item.stream, finished: finished,
                           useVLC: { compatibility = true }, close: close).environmentObject(item.library)
            }
            if showingVideos, let queue {
                QueueTray(queue: queue, current: current, dismiss: { showTray(false) }) { target in
                    showTray(false)
                    if target != current { automaticAdvance = false; request = target }
                }.transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if request != nil {
                VStack {
                    ProgressView(automaticAdvance ? "Opening next video…" : "Opening video…")
                    Button("Cancel") { request = nil }
                }.padding(18).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .environment(\.showVideos, reveal)
        .id(current)
        .task(id: request) {
            guard let target = request, let queue else { return }
            do {
                if automaticAdvance { try await Task.sleep(for: .seconds(3)) }
                let following = try await queue.load(target)
                try Task.checkCancellation()
                guard request == target, phase == .active else { request = nil; return }
                request = nil
                item = following
            } catch { if !Task.isCancelled { request = nil; failed = true } }
        }
        .alert("This video is unavailable.", isPresented: $failed) { Button("OK") {} }
        .modifier(FullscreenOrientation())
        .onAppear { if originalBrightness == nil { originalBrightness = UIScreen.main.brightness } }
        .onDisappear { if let originalBrightness { UIScreen.main.brightness = originalBrightness } }
    }
}

// VLC requests bytes on its input thread. Feed the same authenticated, bounded
// range reader as AVFoundation, without exposing credentials or a loopback server.
final class VideoInput: InputStream, @unchecked Sendable {
    private let reader: NetworkStream
    private var offset: Int64 = 0
    private var status: Stream.Status = .notOpen
    init(_ source: NetworkStream) {
        reader = source.previewStream()
        super.init(data: Data())
    }
    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var hasBytesAvailable: Bool { status == .open && offset < reader.length }
    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        guard key == .fileCurrentOffsetKey, let value = (property as? NSNumber)?.int64Value,
              value >= 0, value <= reader.length else { return false }
        offset = value
        status = .open
        return true
    }
    private final class ResultBox: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        var data: Data?
    }
    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        guard !Thread.isMainThread, status == .open else { return status == .atEnd ? 0 : -1 }
        if offset == reader.length { status = .atEnd; return 0 }
        let end = offset + min(reader.length - offset, Int64(len), 262144)
        let range = offset..<end
        let result = ResultBox()
        let job = Task { @MainActor [reader] in
            result.data = try? await reader.read(range)
            result.ready.signal()
        }
        guard result.ready.wait(timeout: .now() + 30) == .success, let data = result.data,
              data.count == range.count else { job.cancel(); status = .error; return -1 }
        data.copyBytes(to: buffer, count: data.count)
        offset = end
        return data.count
    }
}

private struct VideoCanvas: UIViewRepresentable {
    let player: VLCMediaPlayer
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        player.drawable = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

private struct CompatibilityPlayer: View {
    let item: PlayItem
    let finished: () -> Void
    let close: () -> Void
    let native: () -> Void
    @AppStorage("skipSeconds") private var skip = 15
    @AppStorage("doubleTapSeek") private var taps = true
    @AppStorage("showSkip") private var showSkip = true
    @Environment(\.showVideos) private var showVideos
    @State private var seekUntil = Date.distantPast
    @Environment(\.scenePhase) private var phase
    @State private var player = VLCMediaPlayer()
    @State private var visible = true
    @State private var time = 0.0
    @State private var duration = 0.0
    @State private var playing = false
    @State private var dragging = false
    @State private var started = false
    @State private var ended = false
    @State private var failed = false

    private func checkpoint() {
        guard started, duration > 0, !UserDefaults.standard.bool(forKey: "privatePlayback") else { return }
        item.library.save(ended ? 0 : time, item.movie.id, duration: duration)
    }

    private func seek(_ value: Double) {
        guard duration > 0, player.isSeekable else { return }
        time = min(duration, max(0, value))
        seekUntil = Date().addingTimeInterval(0.5)
        player.position = time / duration
    }

    var body: some View {
        ZStack {
            VideoCanvas(player: player).ignoresSafeArea().allowsHitTesting(false)
            if visible || failed || ended { Color.black.opacity(0.38).ignoresSafeArea().allowsHitTesting(false) }
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(count: 2, coordinateSpace: .local) { location in
                        guard taps else { visible.toggle(); return }
                        let delta = PlaybackPolicy.tapOffset(fraction: Double(location.x / max(1, proxy.size.width)), interval: skip)
                        if delta != 0 { seek(time + Double(delta)) }
                        else if playing { player.pause() } else { player.play() }
                    }
                    .onTapGesture { visible.toggle() }
                    .modifier(PlayerSwipes(width: proxy.size.width, unmute: {
                        if let audio = player.audio, audio.isMuted { audio.isMuted = false }
                    }, close: close))
            }.ignoresSafeArea()
            if visible || failed || ended {
                VStack {
                    HStack {
                        PlayerClose(close: close)
                        if let showVideos { Button("Videos", systemImage: "rectangle.stack", action: showVideos).labelStyle(.iconOnly) }
                        Text(item.movie.title).lineLimit(1)
                        Spacer()
                        Button("Use iOS player", action: native)
                    }
                    Spacer()
                    if failed { Text("VLC couldn’t decode this video.") }
                    else if ended { Text("Video finished") }
                    else {
                        HStack(spacing: 44) {
                            if showSkip { Button { seek(time - Double(skip)) } label: { Image(systemName: "gobackward") } }
                            Button { if playing { player.pause() } else { player.play() } } label: {
                                Image(systemName: playing ? "pause.fill" : "play.fill")
                            }
                            if showSkip { Button { seek(time + Double(skip)) } label: { Image(systemName: "goforward") } }
                        }.font(.largeTitle)
                    }
                    Spacer()
                    HStack {
                        Text(VideoTiming.label(time))
                        Slider(value: $time, in: 0...max(1, duration)) { editing in
                            dragging = editing
                            if !editing { seek(time) }
                        }
                        Text(VideoTiming.label(duration))
                    }.font(.caption.monospacedDigit())
                }.padding().foregroundStyle(.white)
            }
        }
        .statusBarHidden(true)
        .task {
            do {
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playback, mode: .moviePlayback)
                try audio.setActive(true)
            } catch { failed = true; return }
            let media: VLCMedia?
            if let stream = item.stream { media = VLCMedia(stream: VideoInput(stream)) }
            else { media = VLCMedia(url: item.url) }
            guard let media else { failed = true; return }
            FullPlayback.vlcActive = true
            player.media = media
            player.play()
            var tick = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                playing = player.isPlaying
                if player.state == .error { failed = true; return }
                if player.state == .stopped && started {
                    ended = duration > 0 && time >= duration - 1.5
                    failed = !ended
                    if ended {
                        checkpoint()
                        if !UserDefaults.standard.bool(forKey: "privatePlayback") {
                            item.library.update { try $0.watched(true, id: item.movie.id) }
                        }
                        finished()
                    }
                    return
                }
                duration = max(0, Double(media.length.intValue) / 1000)
                if playing && !started {
                    started = true
                    item.library.recordPlayback(item.movie.id, stream: item.stream)
                    seek(PlaybackPolicy.resume(item.movie.position, duration: duration))
                }
                if !dragging && Date() >= seekUntil { time = max(0, Double(player.time.intValue) / 1000) }
                tick += 1
                if tick % 60 == 0 { checkpoint() }
                if !started && tick > 120 { failed = true; player.stop(); return }
            }
        }
        .onChange(of: phase) { _, value in if value == .background { checkpoint(); player.pause() } }
        .onDisappear { FullPlayback.vlcActive = false; checkpoint(); player.stop(); player.drawable = nil }
    }
}

private enum ShowVideosKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}
extension EnvironmentValues {
    var showVideos: (() -> Void)? {
        get { self[ShowVideosKey.self] }
        set { self[ShowVideosKey.self] = newValue }
    }
}

private struct QueueTray: View {
    let queue: PlayQueue
    let current: URL
    let dismiss: () -> Void
    let select: (URL) -> Void
    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.36).ignoresSafeArea().onTapGesture(perform: dismiss)
            VStack(spacing: 8) {
                Capsule().fill(Cinema.silver.opacity(0.6)).frame(width: 40, height: 4)
                HStack {
                    Text("In this queue").font(.headline)
                    if let index = queue.urls.firstIndex(of: current) {
                        Text("\(index + 1) of \(queue.urls.count)").font(.caption.monospacedDigit()).foregroundStyle(Cinema.gold)
                    }
                    Spacer()
                    Button("Hide videos", systemImage: "chevron.down", action: dismiss)
                        .labelStyle(.iconOnly).frame(width: 44, height: 34)
                }.padding(.horizontal, 18)
                VideoStrip(queue: queue, current: current, details: false, select: select)
            }.padding(.vertical, 10)
                .background(Cinema.panel.opacity(0.97), in: RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 10).padding(.bottom, 6)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { value in
            if value.translation.height > 52 && value.translation.height > abs(value.translation.width) { dismiss() }
        })
    }
}

struct VideoStrip: View {
    let queue: PlayQueue
    let current: URL
    let details: Bool
    let select: (URL) -> Void
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 14) {
                    ForEach(queue.urls, id: \.self) { url in
                        Button { select(url) } label: {
                            QueueCard(queue: queue, url: url, playing: url == current, details: details)
                        }.buttonStyle(.plain).id(url)
                    }
                }.padding(.horizontal, details ? 3 : 18)
            }.scrollIndicators(.hidden)
                .onAppear { proxy.scrollTo(current, anchor: .center) }
                .onChange(of: current) { _, next in proxy.scrollTo(next, anchor: .center) }
        }.frame(height: 134)
    }
}

private struct QueueCard: View {
    let queue: PlayQueue
    let url: URL
    let playing: Bool
    let details: Bool
    @State private var image: CGImage?
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                Cinema.velvet
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                else { Image(systemName: "film").font(.title) }
                if playing {
                    Label(details ? "Selected" : "Now playing", systemImage: details ? "checkmark" : "play.fill").font(.caption.bold())
                        .padding(7).background(.black.opacity(0.82), in: Capsule())
                }
            }.frame(width: 156, height: 88).clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(playing ? Cinema.gold : Cinema.silver.opacity(0.18), lineWidth: playing ? 2 : 1) }
            Text(queue.titles[url] ?? url.lastPathComponent).font(.caption.bold()).lineLimit(2, reservesSpace: true)
        }.foregroundStyle(playing ? Cinema.gold : .white).frame(width: 156)
            .task(id: url) {
                let source = queue.poster?(url) ?? queue.artwork[url] ?? url
                if let entry = queue.entries[url], let root = queue.directoryRoot {
                    image = await Stills.shared.savedImage(entry, root: root)
                } else if source.isFileURL {
                    image = await Stills.shared.cachedLocal(source)
                }
                guard image == nil, details, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                let generated: CGImage?
                if let make = queue.makePreview { generated = await make(url) }
                else if url.isFileURL && source == url {
                    generated = await Stills.shared.frame(url)
                } else { return }
                if !Task.isCancelled { image = generated }
            }
    }
}
