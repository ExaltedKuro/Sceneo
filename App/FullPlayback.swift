import AVFoundation
import Combine
import Foundation

@MainActor final class FullPlayback: ObservableObject {
    let player = AVPlayer()
    let captions = CaptionController()
    @Published private(set) var ready = false
    @Published private(set) var failure: String?
    @Published private(set) var tracks: [String] = []
    @Published private(set) var selected: Int?
    @Published private(set) var speed: Float = 1
    @Published private(set) var muted = false
    @Published private(set) var level: Float = 1
    @Published private(set) var finished = false
    @Published var repeatOne = false

    private var group: AVMediaSelectionGroup?
    private var options: [AVMediaSelectionOption] = []
    private var movieID: String?
    private var assetDuration: Double = .nan
    private var network: NetworkStream?
    private weak var library: Library?
    private var observers = Set<AnyCancellable>()
    private var resumeAfterInterruption = false
    private var activeSession = false
    private static weak var current: FullPlayback?
    static var vlcActive = false
    static var isBusy: Bool { current != nil || vlcActive }
    private var adaptive: Bool { UserDefaults.standard.object(forKey: "adaptiveBuffer") as? Bool ?? true }
    private var lastStall = Date.distantPast
    private var lastAdjustment = Date.distantPast

    func adjustBuffer() {
        guard adaptive, let network, let item = player.currentItem, let duration, duration > 0,
              Date().timeIntervalSince(lastAdjustment) >= 5,
              Date().timeIntervalSince(lastStall) >= 25 else { return }
        lastAdjustment = Date()
        let bitrate = Double(network.length) * 8 / duration / 1_000_000
        let speed = StreamStats.shared.rate
        if speed > 0 {
            item.preferredForwardBufferDuration = speed < bitrate * 1.3 ? 18 : (speed < bitrate * 2 ? 9 : 4)
        }
    }

    func step(_ count: Int) {
        guard ready, let item = player.currentItem, pendingPosition == nil,
              count > 0 ? item.canStepForward : item.canStepBackward else { return }
        player.pause()
        finished = false
        item.step(byCount: count)
    }
    private var recorded = false

    func open(_ movie: Movie, url: URL, library: Library, language: String, subtitleLanguage: String = "",
              stream: NetworkStream? = nil) async {
        if let other = Self.current, other !== self {
            other.close()
            other.failure = "Playback moved to another window."
        }
        close()
        Self.current = self
        self.library = library
        movieID = movie.id
        failure = nil
        finished = false
        network = stream
        stream?.enablePlaybackCache()
        let asset = stream?.asset() ?? AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        if stream != nil {
            item.preferredForwardBufferDuration = adaptive ? 3 : 6
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        }
        player.replaceCurrentItem(with: item)
        observe(item)
        do {
            async let loadedDuration = asset.load(.duration)
            async let loadedAudio = asset.loadMediaSelectionGroup(for: .audible)
            guard try await asset.load(.isPlayable) else {
                if player.currentItem === item { fail("This format cannot be played by the native player.") }
                return
            }
            let duration = try await loadedDuration
            let audio = try? await loadedAudio
            guard !Task.isCancelled, player.currentItem === item, failure == nil else { return }
            if let audio {
                group = audio
                options = audio.options.filter { $0.isPlayable }
                tracks = options.map { $0.displayName }
                let tags = options.map { $0.extendedLanguageTag ?? $0.locale?.identifier ?? "" }
                if let index = PlaybackPolicy.match(language, in: tags) {
                    choose(index)
                } else {
                    syncSelection()
                }
            }
            await captions.connect(player: player, item: item, id: movie.id, catalog: library.catalog, language: subtitleLanguage)
            // Asset metadata can arrive before the network player item accepts seeks.
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while item.status == .unknown {
                guard player.currentItem === item, failure == nil, !Task.isCancelled else { return }
                if ContinuousClock.now >= deadline {
                    fail("The video took too long to open. Check your connection and retry.")
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, player.currentItem === item, failure == nil else { return }
            guard item.status == .readyToPlay else { fail("The video could not be loaded."); return }
            assetDuration = duration.seconds
            let start = PlaybackPolicy.resume(movie.position, duration: duration.seconds)
            if start > 0 {
                let ok = await player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                                           toleranceBefore: .zero, toleranceAfter: .zero)
                guard player.currentItem === item else { return }
                if !ok { fail("Could not resume this video."); return }
            }
            guard !Task.isCancelled, player.currentItem === item, failure == nil else { return }
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            activeSession = true
            ready = true
            player.play()
        } catch {
            if !Task.isCancelled, player.currentItem === item {
                fail("Playback could not start. Check the file and audio output, then retry.")
            }
        }
    }

    private func syncSelection() {
        guard let group, let item = player.currentItem else { return }
        let choice = item.currentMediaSelection.selectedMediaOption(in: group)
        selected = options.firstIndex { $0 == choice }
    }

    func choose(_ index: Int) {
        guard let group, options.indices.contains(index), let item = player.currentItem else { return }
        item.select(options[index], in: group)
        syncSelection()
    }

    func setSpeed(_ value: Float) {
        guard value.isFinite, (0.25...4).contains(value) else { return }
        speed = value
        player.defaultRate = value
        if player.rate > 0 { player.rate = value }
    }

    func toggleMute() {
        muted.toggle()
        player.isMuted = muted
    }

    func setLevel(_ value: Float) {
        guard value.isFinite else { return }
        level = min(1, max(0, value))
        player.volume = level
    }

    @Published private(set) var pendingPosition: Double?
    @Published private(set) var seekFailed = false
    private var seekJob: Task<Void, Never>?
    private var seekID = UUID()

    // Publish the destination immediately. Subsequent taps extend that destination
    // even when AVFoundation has not finished decoding the previous seek.
    func skip(by delta: Double) {
        guard let duration,
              let target = PlaybackPolicy.jump(current: player.currentTime().seconds, pending: pendingPosition,
                                               by: delta, duration: duration) else { return }
        requestPosition(target, skip: true)
    }

    func requestPosition(_ seconds: Double, skip: Bool = false) {
        guard ready, let item = player.currentItem, item.status == .readyToPlay,
              let target = PlaybackPolicy.target(seconds, duration: playbackDuration(item)) else { return }
        let token = beginSeek(target)
        seekJob = Task { [weak self] in
            // Superseded tasks bail before issuing a decoder request. No fixed debounce.
            guard let self, !Task.isCancelled, self.seekID == token else { return }
            _ = await self.move(to: target, item: item, token: token, interactive: true, skip: skip)
        }
    }

    private func invalidateSeek() {
        seekID = UUID()
        seekJob?.cancel()
        seekJob = nil
        if pendingPosition != nil {
            player.currentItem?.cancelPendingSeeks()
            pendingPosition = nil
        }
    }

    private func beginSeek(_ target: Double) -> UUID {
        invalidateSeek()
        pendingPosition = target
        seekFailed = false
        return seekID
    }

    // Bookmarks, replay and subtitle synchronization still require exact timing.
    @discardableResult
    func seek(_ seconds: Double) async -> Bool {
        guard ready, let item = player.currentItem, item.status == .readyToPlay,
              let target = PlaybackPolicy.target(seconds, duration: playbackDuration(item)) else { return false }
        let token = beginSeek(target)
        return await move(to: target, item: item, token: token, interactive: false)
    }

    private func move(to target: Double, item: AVPlayerItem, token: UUID, interactive: Bool, skip: Bool = false) async -> Bool {
        let end = playbackDuration(item)
        let window = interactive ? PlaybackPolicy.seekWindow(target: target, duration: end,
                                                            skip: skip, network: network != nil) : 0
        let tolerance = CMTime(seconds: window, preferredTimescale: 600)
        let ok = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                   toleranceBefore: tolerance, toleranceAfter: tolerance)
        guard seekID == token, player.currentItem === item, ready else { return false }
        pendingPosition = nil
        seekJob = nil
        guard ok else { seekFailed = true; return false }
        finished = target >= end
        captions.refresh()
        return true
    }

    func replay() async {
        if await seek(0) { player.play() }
    }

    var duration: Double? { player.currentItem.map { playbackDuration($0) } }

    private func playbackDuration(_ item: AVPlayerItem) -> Double {
        let seconds = item.duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : assetDuration
    }

    func checkpoint() {
        guard ready, pendingPosition == nil, let id = movieID, let item = player.currentItem else { return }
        let time = player.currentTime().seconds
        let duration = playbackDuration(item)
        guard time.isFinite, time >= 0, duration.isFinite, duration > 0 else { return }
        guard !UserDefaults.standard.bool(forKey: "privatePlayback") else { return }
        library?.save(time >= duration - 0.1 ? 0 : time, id, duration: duration)
    }

    private func observe(_ item: AVPlayerItem) {
        let center = NotificationCenter.default
        func listen(_ name: Notification.Name, object: AnyObject? = nil,
                    _ action: @escaping (FullPlayback, Notification) -> Void) {
            center.publisher(for: name, object: object).receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] note in
                    guard let self, let item, self.player.currentItem === item else { return }
                    action(self, note)
                }.store(in: &observers)
        }
        listen(.AVPlayerItemPlaybackStalled, object: item) { model, _ in
            guard model.network != nil, model.ready, model.pendingPosition == nil else { return }
            StreamStats.shared.stalled()
            model.lastStall = Date()
            guard model.adaptive else { return }
            item.preferredForwardBufferDuration = min(24, item.preferredForwardBufferDuration + 6)
        }
        listen(.AVPlayerItemDidPlayToEndTime, object: item) { model, _ in
            guard model.pendingPosition == nil || model.pendingPosition == model.duration, let id = model.movieID else { return }
            model.finished = true
            if !UserDefaults.standard.bool(forKey: "privatePlayback") { model.library?.update { try $0.watched(true, id: id) } }
            if model.repeatOne {
                Task { @MainActor [weak model] in
                    guard let model, model.player.currentItem === item else { return }
                    await model.replay()
                }
            }
        }
        listen(.AVPlayerItemFailedToPlayToEndTime, object: item) { model, _ in
            model.fail("Playback stopped before the video ended.")
        }
        listen(AVPlayerItem.mediaSelectionDidChangeNotification, object: item) { model, _ in
            model.syncSelection()
            model.captions.sync()
        }
        listen(AVAudioSession.routeChangeNotification) { model, note in
            if let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
               reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                model.pauseForDisconnect()
            }
        }
        listen(AVAudioSession.interruptionNotification) { model, note in
            guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
            if type == .began {
                model.resumeAfterInterruption = model.player.rate > 0
                model.player.pause()
                model.checkpoint()
            } else if type == .ended {
                let flags = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let resume = AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume)
                defer { model.resumeAfterInterruption = false }
                guard model.ready, model.resumeAfterInterruption, resume else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    model.player.play()
                } catch { model.fail("Audio output is unavailable.") }
            }
        }
        item.publisher(for: \.status).receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard let self, let item, self.player.currentItem === item, status == .failed else { return }
                self.fail("This file could not be decoded.")
            }.store(in: &observers)
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                if status == .playing, let self, self.ready, let id = self.movieID {
                    self.finished = false
                    if !self.recorded {
                        self.recorded = true
                        self.library?.recordPlayback(id, stream: self.network)
                    }
                }
                if status == .paused { self?.checkpoint() }
            }.store(in: &observers)
    }

    func pauseForDisconnect() {
        resumeAfterInterruption = false
        player.pause()
        checkpoint()
    }

    private func fail(_ message: String) {
        checkpoint()
        ready = false
        player.pause()
        invalidateSeek()
        failure = message
        if Self.current === self { Self.current = nil }
    }

    func close() {
        observers.removeAll()
        captions.disconnect()
        checkpoint()
        invalidateSeek()
        recorded = false
        seekFailed = false
        ready = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        network?.cancel()
        network = nil
        assetDuration = .nan
        options = []
        tracks = []
        selected = nil
        group = nil
        movieID = nil
        resumeAfterInterruption = false
        if activeSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activeSession = false
        }
        if Self.current === self { Self.current = nil }
    }
}
