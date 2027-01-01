#if SCENEO_SMOKE && targetEnvironment(simulator)
import AVFoundation
import VLCKit
import UIKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import Foundation

@MainActor enum SimulatorCheck {
    private final class PlayerSize {
        var value = CGSize.zero
    }

    private static func checkOrientation() async throws -> String? {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow else {
            return "missing simulator window"
        }
        let size = PlayerSize()
        let probe = GeometryReader { proxy in
            Color.black.onChange(of: proxy.size, initial: true) { _, value in size.value = value }
        }.modifier(FullscreenOrientation())
        let host = UIHostingController(rootView: AnyView(probe))
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        try await Task.sleep(for: .seconds(1))
        // UIApplication's supportedInterfaceOrientations(for:) reads plist defaults.
        // Check the actual delegate policy and the space given to player content.
        if UIDevice.current.userInterfaceIdiom != .phone {
            return PlaybackOrientationDelegate.playerWindow == nil ? nil : "iPad unexpectedly locked"
        }
        guard PlaybackOrientationDelegate.orientations(for: window) == .landscape else {
            return "iPhone fullscreen orientation policy"
        }
        guard size.value.width > size.value.height, size.value.height > 0 else {
            return "iPhone fullscreen layout"
        }
        host.rootView = AnyView(Color.clear)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(100))
            if window.bounds.height > window.bounds.width,
               PlaybackOrientationDelegate.orientations(for: window).contains(.portrait) { return nil }
        }
        return PlaybackOrientationDelegate.owner == nil ? "portrait geometry after exit" : "orientation lock cleanup"
    }

    // The hosted simulator has only the test movies and its disposable share.
    // Render the same SwiftUI rail as the gallery at fractional positions in both directions.
    private static func captureIndex() {
        guard ProcessInfo.processInfo.environment["SCENEO_UI_CHECK"] == "1",
              UIDevice.current.userInterfaceIdiom == .phone else { return }
        let file = URL.documentsDirectory.appending(path: "Index.gif")
        let count = 80
        guard let gif = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, count, nil) else { return }
        let options = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        CGImageDestinationSetProperties(gif, options as CFDictionary)
        let letters = Array("ABCDEFGHIJKLMN").map(String.init)
        for i in 0..<count {
            let phase = Double(i) * 2 * Double.pi / Double(count)
            let focus = 6.5 - 5.5 * cos(phase)
            let rail = IndexWave(letters: letters, step: 22, focus: focus)
                .frame(width: 88, height: 340, alignment: .trailing)
                .padding(.trailing, 8).background(Cinema.ink)
            let renderer = ImageRenderer(content: rail)
            renderer.scale = 2
            guard let frame = renderer.cgImage else { return }
            let delay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]]
            CGImageDestinationAddImage(gif, frame, delay as CFDictionary)
        }
        CGImageDestinationFinalize(gif)
    }

    private static func capture(_ name: String) async {
        guard ProcessInfo.processInfo.environment["SCENEO_UI_CHECK"] == "1" else { return }
        try? await Task.sleep(for: .seconds(1))
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try? image.pngData()?.write(to: URL.documentsDirectory.appending(path: name + ".png"))
    }

    private static func checkCloud(_ source: URL) async throws -> Bool {
        let fm = FileManager.default
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let folder = base.appending(path: "Drive")
        let nested = folder.appending(path: "Season 1")
        let clip = nested.appending(path: "Clip.mp4")
        let notes = folder.appending(path: "Notes.txt")
        let index = base.appending(path: "State/links.json")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: clip)
        try Data("test".utf8).write(to: notes)
        let store = CloudStore(index: index)
        let link = try CloudAccess(folder).link(provider: .other, folder: true)
        try store.save(link)
        defer { store.forget(link) }
        guard let saved = CloudStore(index: index).links.first, saved == link else { return false }
        store.setHidden(true, id: saved.id)
        let hidden = CloudStore(index: index)
        guard hidden.links.isEmpty, hidden.allLocations.count == 1 else { return false }
        store.setHidden(false, id: saved.id)
        guard store.links.count == 1 else { return false }
        let (access, _) = try CloudAccess.restore(saved)
        let entries = try access.list(access.root)
        guard entries.count == 2, entries.contains(where: { !$0.folder && $0.name == "Notes.txt" }),
              let child = entries.first(where: { $0.folder }),
              let item = try access.list(child.url).first, item.name == "Clip.mp4",
              (try? access.prepare(index)) == nil else { return false }
        let indexed = try await MediaIndex.cloudRows(saved)
        guard indexed.count == 2, let row = indexed.first(where: { !$0.folder }),
              row.parts == ["Season 1", "Clip.mp4"],
              try row.url(in: access.root).lastPathComponent == "Clip.mp4" else { return false }
        let invalid = IndexedPath(source: saved.id, parts: ["..", "State"], folder: true, revision: "")
        guard (try? invalid.url(in: access.root)) == nil else { return false }
        let first = try await IndexDisk.shared.commit(indexed + indexed, id: saved.id)
        let again = try await IndexDisk.shared.commit(MediaIndex.cloudRows(saved), id: saved.id)
        guard first.count == 2, first == again else { return false }
        let restored = MediaIndex()
        await restored.configure(SharedFolders(), links: [saved], automatic: false)
        restored.scan(SharedFolders(), artwork: true)
        for _ in 0..<200 where restored.running { try await Task.sleep(for: .milliseconds(60)) }
        guard restored.showPreviewResult, await Stills().savedPoster(row),
              await Stills().frame(row.artwork, poster: true) != nil else { return false }
        let combined = restored.videos([], shares: [], links: [saved])
        guard combined.count == 1, combined.first?.path?.id == row.id else { return false }
        let key = try access.prepare(item.url)
        let single = try CloudAccess(clip).link(provider: .other, folder: false)
        let (file, _) = try CloudAccess.restore(single)
        guard (try? file.prepare(notes)) == nil, !(try file.prepare(file.root)).isEmpty else { return false }
        do {
            let library = Library(cloud: saved)
            let movie = try library.networkMovie(id: key, title: item.name)
            library.save(2, movie.id, duration: 12)
        }
        let resumed = try Library(cloud: saved).networkMovie(id: access.prepare(item.url), title: item.name)
        guard resumed.position == 2, try await AVURLAsset(url: item.url).load(.duration).seconds > 0 else { return false }
        store.forget(saved)
        return CloudStore(index: index).links.isEmpty && !fm.fileExists(atPath: saved.database.path)
            && fm.fileExists(atPath: clip.path) && fm.fileExists(atPath: notes.path)
    }

    private static func checkCompatibility(_ url: URL) async throws -> Bool {
        let player = VLCMediaPlayer()
        let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.drawable = canvas
        defer { player.stop(); player.drawable = nil }
        guard let media = VLCMedia(url: url) else { return false }
        player.media = media
        player.play()
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(100))
            if player.state == .error { return false }
            if player.isPlaying && player.time.intValue > 300 { return true }
        }
        return false
    }

    static func run(library: Library, preview: Preview) async {
        let report = URL.documentsDirectory.appending(path: "sceneo-result.txt")
        var stage = "fixture"
        defer { try? stage.write(to: report, atomically: true, encoding: .utf8) }
        guard let source = Bundle.main.url(forResource: "contrast", withExtension: "mp4"),
              let db = library.catalog else { return }
        let token = UUID()
        defer { preview.stop(token) }
        do {
            await capture("Welcome")
            captureIndex()
            stage = "iPhone landscape playback and portrait restoration"
            if let failure = try await checkOrientation() { stage = failure; return }
            stage = "Season grouping, metadata, grid and playback queue"
            let episode = MediaName("Northern.Skies.S02E04.1080p.mkv")
            var notes = FilmInfo()
            notes.readNotes(Data("<movie><rating>8.1</rating><plot>Snow &amp; ice</plot></movie>".utf8))
            let ten = (1...10).reversed().map { URL(fileURLWithPath: "/Clip \($0).mp4") }
            let ordered = PlayQueue(ten) { _ in throw NetworkProblem.connection }
            let grid = await GridOrder.make(ten.map { GridLabel(title: $0.lastPathComponent, folder: false) })
            guard episode.title == "Northern Skies", episode.season == 2, episode.episode == 4,
                  notes.rating == "8.1", notes.synopsis == "Snow & ice",
                  ordered.urls == Array(ten.reversed()), ordered.following(ten[6]) == ten[5],
                  grid.rows.map(\.index) == Array(ten.indices.reversed()),
                  UIImage(named: "Signature") != nil else { return }
            stage = "Files bookmarks, browsing, movie resume and removal"
            guard let cloudFixture = Bundle.main.url(forResource: "playback", withExtension: "mp4"),
                  try await checkCloud(cloudFixture) else { return }
            if ProcessInfo.processInfo.environment["SCENEO_UI_CHECK"] == "1" {
                library.sampleCloud = true
                await capture("Cloud")
                library.sampleCloud = false
                try await Task.sleep(for: .milliseconds(500))
            }
            stage = "VLC decoder"
            guard let mkv = Bundle.main.url(forResource: "compatibility", withExtension: "mkv"),
                  try await checkCompatibility(mkv) else { return }
            stage = "cloud byte reader and queue order"
            let driveFile = DriveEntry(id: "sample", name: "Part 2.mp4", folder: false, bytes: 128)
            let later = DriveEntry(id: "later", name: "Part 10.mp4", folder: false, bytes: 128)
            let queue = PlayQueue([later.url, driveFile.url]) { _ in throw NetworkProblem.connection }
            let provider = NetworkStream(url: driveFile.url, length: driveFile.bytes, revision: nil) { range in Data(range.map { UInt8($0) }) }
            guard queue.following(driveFile.url) == later.url, queue.following(later.url) == nil,
                  try await provider.previewStream().read(3..<6) == Data([3,4,5]),
                  (try? GoogleDrive.scheme("invalid")) == nil,
                  try GoogleDrive.scheme("123-test.apps.googleusercontent.com") == "com.googleusercontent.apps.123-test" else { return }
            stage = "VLC seekable cloud input"
            let input = VideoInput(provider)
            let rangeOK = await Task.detached {
                input.open()
                defer { input.close() }
                var bytes = [UInt8](repeating: 0, count: 4)
                guard input.setProperty(NSNumber(value: 126), forKey: .fileCurrentOffsetKey),
                      input.read(&bytes, maxLength: 4) == 2, bytes[0] == 126, bytes[1] == 127,
                      input.read(&bytes, maxLength: 4) == 0,
                      input.setProperty(NSNumber(value: 1), forKey: .fileCurrentOffsetKey) else { return false }
                return input.read(&bytes, maxLength: 4) == 4 && bytes == [1,2,3,4]
            }.value
            guard rangeOK else { return }
            stage = "watch history"
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let history = WatchHistory(file: file)
            for n in Array(0...21) + [3] {
                let record = Movie(id: String(n), title: "Test", position: 0, favorite: false,
                                   watched: true, queued: false, collection: "", tags: "")
                history.record(record, share: nil, remote: nil)
            }
            let restored = WatchHistory(file: file)
            guard restored.items.count == 20, restored.items.first?.movieID == "3",
                  restored.items.last?.movieID == "2", Set(restored.items.map(\.movieID)).count == 20 else { return }
            stage = "import"
            let original = try Data(contentsOf: source)
            let before = Set(library.movies.map(\.id))
            await library.add(source)
            guard let movie = library.movies.first(where: { !before.contains($0.id) }),
                  library.error == nil else { return }
            let url = library.url(movie)
            guard try Data(contentsOf: url) == original else { return }
            stage = "checkpoint"
            library.save(2, movie.id)
            guard library.movies.first(where: { $0.id == movie.id })?.position == 2 else { return }
            try db.bookmark(movie.id, at: 1, title: "Marker")
            for attempt in 1...2 {
                stage = "preview \(attempt) did not advance"
                preview.start(url, token: token, title: movie.title, catalog: db)
                for _ in 0..<300 {
                    if let player = preview.player, player.currentTime().seconds > 0.15 { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let player = preview.player, player.currentTime().seconds > 0.15 else {
                    stage += " / " + preview.message
                    return
                }
                stage = "mute reset or ownership"
                guard preview.muted, player.isMuted else { return }
                preview.toggleMute(UUID())
                guard player.isMuted else { return }
                preview.toggleMute(token)
                guard !player.isMuted else { return }
                if attempt == 1 {
                    stage = "Three-part preview playback"
                    var reached = 0
                    for _ in 0..<300 {
                        reached = max(reached, preview.clipNumber)
                        if preview.player == nil { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard reached == 3, preview.message == "Preview finished" else { return }
                }
                preview.stop(token)
                guard preview.player == nil, preview.muted else { return }
            }
            stage = "resume isolation"
            guard try db.list().first(where: { $0.id == movie.id })?.position == 2,
                  try db.bookmarks(movie.id).count == 1 else { return }
            stage = "copy cleanup"
            library.remove(movie)
            guard library.error == nil, !FileManager.default.fileExists(atPath: url.path),
                  try db.pendingRemovals().isEmpty, try db.bookmarks(movie.id).isEmpty,
                  try Data(contentsOf: source) == original,
                  Set(library.movies.map(\.id)) == before else { return }
            stage = "full player fixture"
            guard let video = Bundle.main.url(forResource: "playback", withExtension: "mp4") else { return }
            await library.add(video)
            guard let imported = library.movies.first(where: { !before.contains($0.id) }) else { return }
            let copy = library.url(imported)
            stage = "decode two AAC tracks"
            let asset = AVURLAsset(url: copy)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard audioTracks.count == 2 else { return }
            for track in audioTracks {
                guard try hasSignal(asset, track) else { return }
            }
            let full = FullPlayback()
            defer { full.close() }
            stage = "full playback startup"
            await full.open(imported, url: copy, library: library, language: "es", subtitleLanguage: "es")
            guard full.ready, let item = full.player.currentItem else {
                stage += " / " + (full.failure ?? "no player item")
                return
            }
            stage = "decoded video frame and advancing playback clock"
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            var decoded = false
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(100))
                let time = full.player.currentTime()
                if time.seconds > 0.25, output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil {
                    decoded = true
                    break
                }
            }
            item.remove(output)
            guard decoded else { return }
            stage = "preferred audio (\(full.tracks.count) options)"
            guard full.tracks.count == 2,
                  let actualGroup = try await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            func selectedTag() -> String {
                let selected = item.currentMediaSelection.selectedMediaOption(in: actualGroup)
                return selected?.extendedLanguageTag ?? selected?.locale?.identifier ?? ""
            }
            stage += " / " + selectedTag()
            guard selectedTag().hasPrefix("es"), let initial = full.selected else { return }
            stage = "switch to English track"
            full.choose(1 - initial)
            for _ in 0..<40 {
                if selectedTag().hasPrefix("en") { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard selectedTag().hasPrefix("en") else { return }
            stage = "embedded subtitle selection (\(full.captions.tracks.count) tracks)"
            full.player.pause()
            guard let legible = try await item.asset.loadMediaSelectionGroup(for: .legible),
                  let english = full.captions.index(for: "en"),
                  let spanish = full.captions.index(for: "es"), english != spanish else { return }
            func subtitleTag() -> String {
                let selected = item.currentMediaSelection.selectedMediaOption(in: legible)
                return selected?.extendedLanguageTag ?? selected?.locale?.identifier ?? ""
            }
            stage += " / " + subtitleTag()
            guard subtitleTag().hasPrefix("es"), full.captions.selected == spanish else { return }
            full.captions.choose(english)
            try await Task.sleep(for: .milliseconds(300))
            stage = "switch embedded subtitles without changing audio"
            guard subtitleTag().hasPrefix("en"), full.captions.selected == english,
                  selectedTag().hasPrefix("en") else { return }
            stage = "external SRT"
            guard let srt = Bundle.main.url(forResource: "english", withExtension: "srt"),
                  let vtt = Bundle.main.url(forResource: "spanish", withExtension: "vtt") else { return }
            await full.captions.load(srt)
            guard await full.seek(4.75), full.captions.visible == "Color bars",
                  full.captions.selected == nil else { return }
            stage = "delay and overlapping external and embedded tracks"
            full.captions.adjust(delay: 1, enabled: true)
            guard full.captions.visible.isEmpty else { return }
            stage = "WebVTT with embedded English"
            await full.captions.load(vtt)
            full.captions.choose(english)
            try await Task.sleep(for: .milliseconds(300))
            guard full.captions.visible == "Barras de color", subtitleTag().hasPrefix("en") else { return }
            full.captions.adjust(delay: -0.5, enabled: false)
            guard full.captions.visible.isEmpty else { return }
            full.captions.adjust(delay: -0.5, enabled: true)
            stage = "local scrub images and rapid seeks"
            guard try await NetworkCheck.verifyScrubbing(full, url: copy, stream: nil) else { return }
            stage = "external subtitle seek"
            guard await full.seek(8.5), full.captions.visible == "Última secuencia" else { return }
            full.player.play()
            stage = "player gain, mute and rate"
            full.setLevel(0.25)
            full.toggleMute()
            guard full.player.isMuted, abs(full.player.volume - 0.25) < 0.01 else { return }
            full.toggleMute()
            full.setSpeed(1.5)
            guard !full.player.isMuted, full.player.defaultRate == 1.5 else { return }
            stage = "disconnect pause and seek"
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(), userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                ])
            try await Task.sleep(for: .milliseconds(250))
            guard full.player.rate == 0, await full.seek(4) else { return }
            full.close()
            stage = "durable checkpoint"
            guard let saved = try db.list().first(where: { $0.id == imported.id }),
                  abs(saved.position - 4) < 0.15 else { return }
            stage = "saved shelf"
            library.favorite(saved)
            library.update { try $0.queue(saved.id) }
            guard let pick = try db.savedTitles().first(where: { $0.id == saved.id }), pick.favorite, pick.queued else { return }
            stage = "smart collections and private playback"
            let card = LibraryVideo(id: saved.id, title: "Winter", source: "On device", added: Date(), movie: pick)
            guard SmartRule(query: "winter snow -trailer", state: "Favorites").includes(card, labels: "snow"),
                  !SmartRule(query: "-winter").includes(card, labels: "") else { return }
            let previous = WatchHistory.shared.items
            UserDefaults.standard.set(true, forKey: "privatePlayback")
            library.recordPlayback(saved.id, stream: nil)
            UserDefaults.standard.removeObject(forKey: "privatePlayback")
            guard previous == WatchHistory.shared.items else { return }
            stage = "transfer matching and bookmark merge"
            let keys = try await Transfer.keys(library)
            let snapshot = try Transfer.make(library, keys: keys)
            let exported = URL.temporaryDirectory.appending(path: UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: exported) }
            try JSONEncoder().encode(snapshot).write(to: exported)
            let received = try Transfer.read(exported)
            let originalMarks = try db.bookmarks(saved.id).count
            library.favorite(pick)
            guard try received.apply(library, keys: keys) > 0,
                  try db.movie(id: saved.id)?.favorite == true,
                  try db.bookmarks(saved.id).count == originalMarks else { return }
            stage = "two-device shared folder sync"
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let syncLink = try CloudAccess(directory).link(provider: .other, folder: true)
            let device = SyncState(link: syncLink)
            let (firstWrite, _) = try await Task.detached { try device.exchange(snapshot) }.value
            let (otherDevice, _) = try await Task.detached { try device.exchange(Transfer()) }.value
            guard !firstWrite.records.isEmpty, firstWrite.records == otherDevice.records,
                  let entry = otherDevice.records.first else { return }
            var changed = otherDevice
            changed.records[0].marks.append(Transfer.Mark(time: 2, name: "Synced"))
            let baseline = [entry.key: try SyncState.signature(entry)]
            let combined = try SyncState.merge(changed, otherDevice, since: baseline)
            guard combined.records.first?.marks.contains(where: { $0.name == "Synced" }) == true else { return }
            await capture("Home")
            stage = "preview details"
            guard let duration = await PreviewMedia(copy, stream: nil).runtime(), abs(duration - 12) < 0.25 else { return }
            if ProcessInfo.processInfo.environment["SCENEO_UI_CHECK"] == "1" {
                let store = UserDefaults.standard
                let originalSetting = store.object(forKey: "automatic")
                store.set(false, forKey: "automatic")
                library.sampleDetails = pick
                for _ in 0..<150 {
                    if library.measuredSample != nil { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let timing = library.measuredSample, let left = timing.remaining,
                      abs(left - 8) < 0.25, let cached = library.lastRuntime(saved.id), abs(cached - 12) < 0.25 else { return }
                await capture("Details")
                library.sampleDetails = nil
                try await Task.sleep(for: .milliseconds(500))
                store.set(originalSetting, forKey: "automatic")
            }
            stage = "resume at checkpoint"
            await full.open(saved, url: copy, library: library, language: "en")
            guard full.ready, abs(full.player.currentTime().seconds - 4) < 0.5 else { return }
            stage = "restored external subtitle"
            full.captions.refresh()
            guard full.captions.file?.delay == -0.5, full.captions.visible == "Barras de color" else { return }
            stage = "natural completion and watched state"
            guard await full.seek(10.5) else { return }
            full.player.play()
            for _ in 0..<100 {
                if full.finished { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard full.finished, let watched = try db.list().first(where: { $0.id == imported.id }),
                  watched.watched, watched.position == 0 else { return }
            stage = "replay from beginning"
            await full.replay()
            try await Task.sleep(for: .milliseconds(500))
            guard full.player.currentTime().seconds < 3, full.player.rate > 0 else { return }
            stage = "repeat one"
            full.repeatOne = true
            guard await full.seek(11) else { return }
            full.player.play()
            for _ in 0..<80 {
                try await Task.sleep(for: .milliseconds(100))
                if full.player.currentTime().seconds < 3 && full.player.rate > 0 { break }
            }
            guard full.player.currentTime().seconds < 3, full.player.rate > 0 else { return }
            full.close()
            library.remove(imported)
            stage = "subtitle cleanup"
            guard try db.subtitle(imported.id) == nil, FileManager.default.fileExists(atPath: vtt.path) else { return }
            guard library.error == nil, Set(library.movies.map(\.id)) == before else { return }
            stage = await NetworkCheck.run()
        } catch {
            stage += " / " + String(describing: error)
        }
    }

    private static func hasSignal(_ asset: AVAsset, _ track: AVAssetTrack) throws -> Bool {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        for _ in 0..<20 {
            guard let sample = output.copyNextSampleBuffer(),
                  let block = CMSampleBufferGetDataBuffer(sample) else { break }
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes >= 2, bytes.isMultiple(of: 2) else { continue }
            var pcm = [Int16](repeating: 0, count: bytes / 2)
            let status = pcm.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            if status == 0, pcm.contains(where: { abs(Int($0)) > 40 }) { return true }
        }
        return false
    }
}
#endif
