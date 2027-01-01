#if SCENEO_SMOKE && targetEnvironment(simulator)
import Foundation
import AVFoundation

@MainActor enum NetworkCheck {
    static func verifyScrubbing(_ session: FullPlayback, url: URL, stream: NetworkStream?) async throws -> Bool {
        session.player.pause()
        guard let duration = session.duration, duration > 9, await session.seek(2) else { return false }
        let frames = ScrubFrames()
        defer { frames.stop() }
        frames.update(3, duration: duration, url: url, stream: stream)
        for _ in 0..<100 {
            if frames.image != nil || frames.unavailable { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard let first = frames.image else { return false }
        for sample in [4.0, 5, 7, 8] { frames.update(sample, duration: duration, url: url, stream: stream) }
        for _ in 0..<100 {
            if frames.image !== first || frames.unavailable { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard let second = frames.image, second !== first,
              abs(session.player.currentTime().seconds - 2) < 0.15 else { return false }
        frames.stop()
        session.requestPosition(1)
        session.skip(by: 3)
        session.skip(by: 4)
        session.skip(by: -2)
        guard session.pendingPosition == 6 else { return false }
        for _ in 0..<100 {
            if session.pendingPosition == nil { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        return session.pendingPosition == nil && !session.seekFailed && session.player.rate == 0 &&
            abs(session.player.currentTime().seconds - 6) < 0.25
    }

    static func run() async -> String {
        guard let password = ProcessInfo.processInfo.environment["SCENEO_FIXTURE_PASSWORD"],
              !password.isEmpty else { return "LOCAL ONLY" }
        guard let fixture = Bundle.main.url(forResource: "playback", withExtension: "mp4"),
              let reference = try? Data(contentsOf: fixture) else { return "Missing network fixture" }
        let http = "http://127.0.0.1:18781"
        let https = "https://127.0.0.1:18782"
        var stage = "range rejection"
        do {
            for path in ["ignore", "redirect"] {
                let test = try NetworkConnection(address: http + "/" + path, kind: .direct, allowHTTP: true)
                do {
                    _ = try await test.open(test.root)
                    return "Accepted invalid server response"
                } catch NetworkProblem.unsupported where path == "ignore" {
                } catch NetworkProblem.redirect where path == "redirect" {
                }
            }
            stage = "WebDAV credentials"
            let denied = try NetworkConnection(address: https + "/dav/", kind: .dav)
            do {
                _ = try await denied.list(denied.root)
                return "WebDAV allowed anonymous access"
            } catch NetworkProblem.permission {}
            var errors = [String]()
            var verified = [String]()
            for (name, kind, address) in [
                ("HTTP", SourceKind.direct, http + "/movie.mp4"),
                ("HTTPS", .direct, https + "/movie.mp4"),
                ("WebDAV", .dav, https + "/dav/"),
                ("SMB", .smb, "smb://127.0.0.1:18783/videos/")
            ] {
                do {
                    stage = name + " connect"
                    let auth = kind != .direct
                    let server = try NetworkConnection(address: address, kind: kind, user: auth ? "viewer" : "",
                        password: auth ? password : "", allowHTTP: true)
                    try await server.connect()
                    var url = server.root
                    var saved: SharedFolder?
                    let store = SharedFolders()
                    defer { if let saved { store.remove(saved) } }
                    if kind == .smb {
                        stage = "SMB library listing"
                        let rows = try await server.list(server.root)
                        guard let folder = rows.first, folder.folder, folder.name == "Season 1",
                              rows.contains(where: { $0.name == "notes.txt" }),
                              rows.contains(where: { $0.name == "movie.mp4" }) else { errors.append(stage); continue }
                        let share = try store.save(root: server.root, label: "Test", encrypted: true,
                                                   user: "viewer", password: password, remember: false)
                        saved = share
                        let restored = SharedFolders()
                        guard restored.items.contains(share), !share.remembered,
                              !FileManager.default.fileExists(atPath: share.database.path) else { errors.append(stage); continue }
                        stage = "SMB subfolder"
                        guard let file = try await server.list(folder.url).first, file.name == "movie.mp4" else {
                            errors.append(stage); continue
                        }
                        url = file.url
                        stage = "SMB folder navigation cache"
                        let other = try NetworkConnection(address: address, kind: kind)
                        guard server.cachedListing(server.root)?.rows == rows,
                              let snapshot = server.cachedListing(folder.url), snapshot.rows.first == file,
                              !snapshot.needsRefresh(at: snapshot.requested),
                              snapshot.needsRefresh(at: snapshot.requested.advanced(by: .seconds(3600))),
                              other.cachedListing(server.root) == nil else { errors.append(stage); continue }
                        stage = "SMB folder revalidation"
                        let fresh = try await server.list(folder.url)
                        guard let updated = server.cachedListing(folder.url),
                              updated !== snapshot, updated.rows == fresh, updated.rows == snapshot.rows else {
                            errors.append(stage); continue
                        }
                        stage = "SMB saved session reuse"
                        let browser = MediaIndex()
                        browser.opened(share, server: server)
                        guard browser.reusableServer(for: share) == nil else { errors.append(stage); continue }
                        let remembered = SharedFolder(id: share.id, root: share.root, label: share.label,
                                                      encrypted: true, needsLogin: true, remembered: true)
                        browser.opened(remembered, server: server)
                        guard browser.reusableServer(for: remembered) === server else { errors.append(stage); continue }
                        stage = "SMB persistent listings and sign-in isolation"
                        await FolderCache.shared.save(rows, in: server.root, share: remembered)
                        guard await FolderCache().load(server.root, share: remembered) == rows,
                              await FolderCache().load(server.root, share: share) == nil else { errors.append(stage); continue }
                    } else if kind != .direct {
                        stage = "HTTPS WebDAV library restore"
                        let web = try store.save(root: server.root, label: "Cloud", encrypted: true,
                                                user: "viewer", password: password, remember: false)
                        defer { store.remove(web) }
                        guard web.kind == .dav, SharedFolders().items.contains(web) else { errors.append(stage); continue }
                        store.setHidden(true, id: web.id)
                        guard !SharedFolders().items.contains(where: { $0.id == web.id }) else { errors.append(stage); continue }
                        store.setHidden(false, id: web.id)
                        guard SharedFolders().items.contains(where: { $0.id == web.id }) else { errors.append(stage); continue }
                        stage = name + " list"
                        let rows = try await server.list(server.root)
                        guard rows.count == 1, let row = rows.first, !row.folder else {
                            errors.append(stage + " returned \(rows.count) entries")
                            continue
                        }
                        url = row.url
                    }
                    stage = name + " stat"
                    let stream = try await server.open(url)
                    stage = name + " random byte reads"
                    guard stream.length == Int64(reference.count),
                          try await stream.read(130..<259) == reference.subdata(in: 130..<259),
                          try await stream.read((stream.length - 32)..<stream.length) == reference.suffix(32)
                    else { errors.append(stage); continue }
                    stage = name + " offline copy"
                    let staged = try await OfflineStore.stage(stream.previewStream()) { _ in }
                    defer { try? FileManager.default.removeItem(at: staged) }
                    guard try Data(contentsOf: staged) == reference else { errors.append(stage); continue }
                    stage = name + " runtime"
                    let media = PreviewMedia(stream.playbackURL, stream: stream)
                    guard let duration = await media.runtime(), abs(duration - 12) < 0.25 else { errors.append(stage); continue }
                    stage = name + " playback"
                    let memory = Library(memory: saved == nil, share: saved)
                    let movie = try memory.networkMovie(id: stream.mediaID, title: stream.title)
                    if saved != nil {
                        stage = "SMB recursive search"
                        let scanner = MediaIndex()
                        if let saved { scanner.opened(saved, server: server) }
                        scanner.scan(store, refresh: true)
                        for _ in 0..<150 {
                            if !scanner.running { break }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        guard !scanner.running, scanner.hits.filter({ !$0.entry.folder }).count == 2,
                              scanner.hits.contains(where: { $0.entry.folder && $0.entry.name == "Season 1" }),
                              let hit = scanner.hits.first(where: { $0.entry.url == url }), hit.stack.count == 2 else {
                            errors.append(stage); continue
                        }
                        stage = "SMB offline index restore"
                        let restoredIndex = MediaIndex()
                        await restoredIndex.configure(store, links: [], automatic: false)
                        guard restoredIndex.videos([], shares: store.items, links: []).count == 2,
                              restoredIndex.hits.contains(where: { $0.entry.url == url }) else {
                            errors.append(stage); continue
                        }
                        stage = "SMB automatic incremental artwork"
                        await Stills.shared.clear(root: server.root)
                        guard let top = scanner.hits.first(where: { !$0.entry.folder && $0.stack.count == 1 }),
                              await Stills.shared.frame(top.entry.url, connection: server, revision: top.entry.revision) != nil else {
                            errors.append(stage); continue
                        }
                        scanner.refreshSMB(store, ids: [hit.share.id])
                        for _ in 0..<240 where scanner.running { try await Task.sleep(for: .milliseconds(100)) }
                        guard !scanner.running, scanner.lastCounts.cached == 1, scanner.lastCounts.generated == 1,
                              await Stills().savedImage(hit.entry, root: server.root) != nil else {
                            errors.append(stage); continue
                        }
                        stage = "SMB bulk and persistent artwork"
                        scanner.scan(store, artwork: true)
                        for _ in 0..<240 where scanner.running { try await Task.sleep(for: .milliseconds(100)) }
                        guard scanner.showPreviewResult, scanner.lastCounts.cached == 2, scanner.lastCounts.generated == 0,
                              await Stills().savedImage(hit.entry, root: server.root) != nil else {
                            errors.append(stage); continue
                        }
                        stage = "SMB search result thumbnails"
                        let results = await LibraryResults.search(hit.entry.name, movies: [], hits: restoredIndex.hits,
                            shares: store.items, links: [], rows: restoredIndex.rows, labels: [:])
                        guard let match = results.videos.first(where: { $0.entry.url == url }),
                              await SearchThumbnail.load(.network(match), index: MediaIndex()) != nil else {
                            errors.append(stage); continue
                        }
                        stage = "SMB midpoint artwork"
                        guard await Stills.shared.frame(url, connection: server) != nil else { errors.append(stage); continue }
                        stage = "SMB muted preview"
                        let preview = Preview()
                        defer { preview.stop() }
                        preview.start(stream.playbackURL, token: UUID(), title: stream.title,
                                      catalog: memory.catalog, stream: stream, media: media)
                        for _ in 0..<100 {
                            if (preview.player?.currentTime().seconds ?? 0) > 0.15 { break }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        guard preview.player?.isMuted == true, (preview.player?.currentTime().seconds ?? 0) > 0.15,
                              !WatchHistory.shared.items.contains(where: { $0.movieID == movie.id }),
                              try memory.catalog?.movie(id: movie.id)?.position == 0 else {
                            errors.append(stage + " " + preview.message); continue
                        }
                        stage = "SMB playback"
                    }
                    let player = FullPlayback()
                    defer { player.close() }
                    await player.open(movie, url: stream.playbackURL, library: memory, language: "en", stream: stream)
                    guard player.ready, let item = player.player.currentItem else {
                        errors.append(stage + " " + (player.failure ?? "not ready"))
                        continue
                    }
                    stage = name + " scrub images and rapid seeks"
                    guard try await verifyScrubbing(player, url: stream.playbackURL, stream: stream) else {
                        errors.append(stage); continue
                    }
                    stage = name + " seek"
                    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
                    item.add(output)
                    defer { item.remove(output) }
                    guard item.status == .readyToPlay else { errors.append(stage + " premature readiness"); continue }
                    guard await player.seek(6) else {
                        errors.append(stage + " status=\(item.status.rawValue) duration=\(item.duration.seconds)")
                        continue
                    }
                    player.player.play()
                    var decoded = false
                    for _ in 0..<80 {
                        try await Task.sleep(for: .milliseconds(100))
                        let now = player.player.currentTime()
                        if now.seconds > 6.1, output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil {
                            decoded = true
                            break
                        }
                    }
                    guard decoded else { errors.append(name + " decode"); continue }
                    player.pauseForDisconnect()
                    guard let checkpoint = memory.movies.first?.position, checkpoint >= 6 else {
                        errors.append(name + " network progress")
                        continue
                    }
                    if let saved {
                        stage = "SMB history and poster"
                        guard let card = WatchHistory().items.first, card.shareID == saved.id, card.remote == url else {
                            errors.append(stage); continue
                        }
                        for _ in 0..<50 {
                            if FileManager.default.fileExists(atPath: card.poster.path) { break }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        guard await Stills.shared.frame(card.poster, poster: true) != nil else { errors.append(stage); continue }
                        stage = "SMB saved shelf"
                        memory.favorite(movie)
                        memory.update { try $0.queue(movie.id) }
                        let shelf = SavedTitles()
                        await shelf.reload([saved])
                        guard let pick = shelf.remote.first, pick.remote == url, pick.movie.favorite, pick.movie.queued,
                              let savedTime = card.position, savedTime >= 6, let length = card.duration, length >= savedTime else {
                            errors.append(stage); continue
                        }
                        stage = "SMB resume after reopening"
                        let reopened = try await server.open(url)
                        let record = try Library(share: saved).networkMovie(id: reopened.mediaID, title: reopened.title)
                        guard record.position >= 6 else { errors.append(stage); continue }
                    }
                    verified.append(name)
                } catch {
                    let problem = error as NSError
                    errors.append("\(stage) \(problem.domain) \(problem.code)")
                }
            }
            return errors.isEmpty ? "PASS " + verified.joined(separator: " ") : errors.joined(separator: " / ")
        } catch {
            let problem = error as NSError
            return "\(stage) \(problem.domain) \(problem.code)"
        }
    }
}
#endif
