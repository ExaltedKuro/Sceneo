import SwiftUI
import AVKit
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
}

struct PlayQueue {
    private(set) var urls: [URL]
    let load: @MainActor (URL) async throws -> PlayItem

    init(_ urls: [URL], load: @escaping @MainActor (URL) async throws -> PlayItem) {
        self.urls = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        self.load = load
    }

    func following(_ url: URL) -> URL? {
        guard let i = urls.firstIndex(of: url), i + 1 < urls.count else { return nil }
        return urls[i + 1]
    }

    @MainActor static func device(_ library: Library) -> PlayQueue {
        let movies = library.movies.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        var queue = PlayQueue([]) { url in
            guard let movie = library.movies.first(where: { $0.id == url.lastPathComponent }) else { throw NetworkProblem.changed }
            return PlayItem(movie: movie, library: library, url: url)
        }
        queue.urls = movies.map { library.url($0) }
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

// Attach to the empty video surface, behind the timeline, buttons and menus.
struct PlayerSwipes: ViewModifier {
    let width: CGFloat
    let level: () -> Float
    let change: (Float) -> Void
    let close: () -> Void
    @AppStorage("swipeVolume") private var volume = true
    @AppStorage("swipeDismiss") private var exit = true
    @GestureState private var initial: Float?

    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 14)
            .updating($initial) { _, value, _ in if value == nil { value = level() } }
            .onChanged { event in
                let delta = event.translation
                guard volume, event.startLocation.x < width / 2, abs(delta.height) > abs(delta.width) * 1.3 else { return }
                change(min(1, max(0, (initial ?? level()) - Float(delta.height / 240))))
            }.onEnded { event in
                if exit && PlaybackPolicy.dismissSwipe(start: event.startLocation.x, width: width,
                    dx: event.translation.width, dy: event.translation.height) { close() }
            })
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
    private func close() { advancing = false; presented = false }
    init(item: PlayItem, queue: PlayQueue?, presented: Binding<Bool>) {
        self._presented = presented
        self._item = State(initialValue: item)
        self.queue = queue
    }
    @AppStorage("autoplayNext") private var autoplay = false
    @State private var advancing = false
    @State private var failed = false
    @State private var compatibility = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let next = queue?.following(item.stream?.source ?? item.url)
        let finished: () -> Void = {
            if autoplay && next != nil && phase == .active { advancing = true }
        }
        ZStack {
            if compatibility {
                CompatibilityPlayer(item: item, finished: finished, close: close) { compatibility = false }
            } else {
                FullPlayer(movie: item.movie, url: item.url, stream: item.stream, finished: finished,
                           useVLC: { compatibility = true }, close: close).environmentObject(item.library)
            }
            if advancing {
                VStack {
                    ProgressView("Opening next video…")
                    Button("Cancel") { advancing = false }
                }.padding(18).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .id(item.movie.id)
        .task(id: advancing) {
            guard advancing, let next, let queue else { return }
            do {
                try await Task.sleep(for: .seconds(3))
                let following = try await queue.load(next)
                try Task.checkCancellation()
                guard advancing, phase == .active else { advancing = false; return }
                advancing = false
                item = following
            } catch { if !Task.isCancelled { advancing = false; failed = true } }
        }
        .alert("The next video is unavailable.", isPresented: $failed) { Button("OK") {} }
        .modifier(FullscreenOrientation())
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
    @State private var volumeNotice = ""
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
                Color.clear.contentShape(Rectangle()).onTapGesture { visible.toggle() }
                    .modifier(PlayerSwipes(width: proxy.size.width, level: { Float(player.audio?.volume ?? 100) / 100 },
                        change: { value in
                            guard let audio = player.audio else { return }
                            audio.isMuted = false
                            audio.volume = Int32(value * 100)
                            volumeNotice = "Volume \(Int(value * 100))%"
                        }, close: close))
            }.ignoresSafeArea()
            if visible || failed || ended {
                VStack {
                    HStack {
                        PlayerClose(close: close)
                        Text(item.movie.title).lineLimit(1)
                        Spacer()
                        Button("Use iOS player", action: native)
                    }
                    Spacer()
                    if failed { Text("VLC couldn’t decode this video.") }
                    else if ended { Text("Video finished") }
                    else {
                        HStack(spacing: 44) {
                            Button { seek(time - 15) } label: { Image(systemName: "gobackward.15") }
                            Button { if playing { player.pause() } else { player.play() } } label: {
                                Image(systemName: playing ? "pause.fill" : "play.fill")
                            }
                            Button { seek(time + 15) } label: { Image(systemName: "goforward.15") }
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
            if !volumeNotice.isEmpty {
                Text(volumeNotice).padding(12).background(.thinMaterial, in: Capsule()).allowsHitTesting(false)
                    .task(id: volumeNotice) {
                        try? await Task.sleep(for: .milliseconds(800))
                        if !Task.isCancelled { volumeNotice = "" }
                    }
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
        .onDisappear { checkpoint(); player.stop(); player.drawable = nil }
    }
}
