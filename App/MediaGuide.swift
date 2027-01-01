import SwiftUI
import AVFoundation
import CryptoKit
import ImageIO

struct MediaName {
    let title: String
    let year: String?
    let season: Int?
    let episode: Int?
    var group: String? { season.map { title + " · Season " + String($0) } }
    private static let episodePattern = try! NSRegularExpression(pattern: #"(?i)\b(?:s(?:eason)?\s*0*(\d{1,3})\s*e(?:pisode)?\s*0*(\d{1,4})|(\d{1,2})x(\d{1,4}))\b"#)
    private static let yearPattern = try! NSRegularExpression(pattern: #"\b(19[0-9]{2}|20[0-9]{2})\b"#)
    init(_ name: String) {
        let file = name as NSString
        let base = ["mkv","mp4","mov","avi","m4v","wmv","webm","ts","mpg","mpeg","flv"].contains(file.pathExtension.lowercased()) ? file.deletingPathExtension : name
        let clean = base.replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
        let range = NSRange(clean.startIndex..., in: clean)
        let text = clean as NSString
        let match = Self.episodePattern.firstMatch(in: clean, range: range)
        let date = Self.yearPattern.firstMatch(in: clean, range: range)
        func number(_ i: Int) -> Int? {
            guard let found = match?.range(at: i), found.location != NSNotFound else { return nil }
            return Int(text.substring(with: found))
        }
        season = number(1) ?? number(3)
        episode = number(2) ?? number(4)
        year = date.map { text.substring(with: $0.range) }
        let cut = min(match?.range.location ?? text.length, date?.range.location ?? text.length)
        let prefix = text.substring(to: cut).trimmingCharacters(in: CharacterSet(charactersIn: " -[("))
        title = prefix.isEmpty ? clean : prefix
    }
}

struct FilmInfo {
    var title = ""
    var synopsis = ""
    var date = ""
    var rating = ""
    var poster: CGImage?

    mutating func readNotes(_ data: Data) {
        // Only extract literal fields. Never follow URLs or XML entity references.
        guard data.count <= 524288, let xml = String(data: data, encoding: .utf8) else { return }
        func field(_ key: String) -> String? {
            guard let open = xml.range(of: "<" + key + ">", options: .caseInsensitive),
                  let close = xml.range(of: "</" + key + ">", options: .caseInsensitive, range: open.upperBound..<xml.endIndex) else { return nil }
            return String(xml[open.upperBound..<close.lowerBound].prefix(3000))
                .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        title = field("title") ?? title
        synopsis = field("plot") ?? field("outline") ?? synopsis
        date = field("premiered") ?? field("aired") ?? field("year") ?? date
        rating = field("rating") ?? field("mpaa") ?? rating
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 8_388_608, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 480,
            kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
    }

    static func read(_ media: PreviewMedia) async -> FilmInfo {
        var info = FilmInfo()
        if let tags = try? await media.asset.load(.commonMetadata) {
            for tag in tags where !Task.isCancelled {
                guard let key = tag.commonKey else { continue }
                if key == .commonKeyArtwork {
                    if let bytes = try? await tag.load(.dataValue) { info.poster = thumbnail(bytes) }
                } else if let text = try? await tag.load(.stringValue) {
                    if key == .commonKeyTitle { info.title = text }
                    if key == .commonKeyDescription { info.synopsis = text }
                    if key == .commonKeyCreationDate { info.date = text }
                }
            }
        }
        if !Task.isCancelled, let tags = try? await media.asset.load(.metadata),
           let rating = tags.first(where: { $0.identifier?.rawValue.lowercased().contains("rating") == true }),
           let text = try? await rating.load(.stringValue) { info.rating = text }
        if let remote = media.remote, !Task.isCancelled {
            if let notes = await remote.companion([".nfo"], limit: 524288) { info.readNotes(notes) }
            if info.poster == nil, let data = await remote.companion(["-poster.jpg", ".jpg", ".png"], limit: 8_388_608) {
                info.poster = thumbnail(data)
            }
        }
        return info
    }
}

struct MediaFacts: View {
    let title: String
    let url: URL
    let stream: NetworkStream?
    @State private var facts = FilmInfo()
    var body: some View {
        let parsed = MediaName(title)
        let tags = [parsed.group, parsed.episode.map { "Episode " + String($0) },
                    facts.date.isEmpty ? parsed.year : facts.date,
                    facts.rating.isEmpty ? nil : "★ " + facts.rating].compactMap { $0 }
        HStack(alignment: .top, spacing: 14) {
            if let poster = facts.poster {
                Image(decorative: poster, scale: 1).resizable().scaledToFit().frame(width: 90)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 6) {
                if !facts.title.isEmpty && facts.title != title { Text(facts.title).font(.headline) }
                if !tags.isEmpty { Text(tags.joined(separator: "  ·  ")).font(.caption.bold()).foregroundStyle(Cinema.gold) }
                if !facts.synopsis.isEmpty { Text(facts.synopsis).font(.callout).foregroundStyle(Cinema.silver) }
            }
        }.task(id: title) {
            let media = PreviewMedia(url, stream: stream)
            defer { media.remote?.cancel() }
            let loaded = await FilmInfo.read(media)
            if !Task.isCancelled { facts = loaded }
        }
    }
}

struct GuideGroup: Identifiable {
    var id: String { title }
    let title: String
    let rows: [LibraryVideo]

    static func seasons(_ videos: [LibraryVideo]) async -> [GuideGroup] {
        var groups = [String: [(Int, LibraryVideo)]]()
        for video in videos {
            if Task.isCancelled { return [] }
            let parsed = MediaName(video.title)
            if let group = parsed.group, let episode = parsed.episode { groups[group, default: []].append((episode, video)) }
        }
        return groups.map { GuideGroup(title: $0.key, rows: $0.value.sorted { $0.0 < $1.0 }.map(\.1)) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // Hash equal-size local candidates only. Do not download remote movies to compare them.
    static func duplicates(_ videos: [LibraryVideo], files: [String: URL]) async -> [GuideGroup] {
        var sizes = [Int: [LibraryVideo]]()
        var names = [String: [LibraryVideo]]()
        for video in videos {
            if Task.isCancelled { return [] }
            names[video.title.lowercased(), default: []].append(video)
            if let file = files[video.id], let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                sizes[size, default: []].append(video)
            }
        }
        var hashes = [String: [LibraryVideo]]()
        for group in sizes.values where group.count > 1 {
            for item in group {
                guard let file = files[item.id], let input = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? input.close() }
                var hash = SHA256()
                do {
                    while let bytes = try input.read(upToCount: 1048576), !bytes.isEmpty {
                        if Task.isCancelled { return [] }
                        hash.update(data: bytes)
                    }
                    hashes[hash.finalize().description, default: []].append(item)
                } catch { continue }
            }
        }
        var result = hashes.values.filter { $0.count > 1 }.enumerated().map {
            GuideGroup(title: "Identical copies · \($0.offset + 1)", rows: $0.element)
        }
        for (name, group) in names where group.count > 1 && group.contains(where: { $0.movie == nil }) {
            result.append(GuideGroup(title: "Same name · " + name, rows: group))
        }
        return result
    }
}

struct GuideBrowser: View {
    let videos: [LibraryVideo]
    let duplicates: Bool
    @EnvironmentObject private var library: Library
    @State private var groups: [GuideGroup]?
    @State private var selected: LibraryVideo?

    private func row(_ video: LibraryVideo) -> some View {
        let path: String
        if let indexed = video.path { path = indexed.parts.dropLast().joined(separator: "/") }
        else { path = String(video.id.suffix(12)) }
        let subtitle = video.source + " · " + path
        return Button { selected = video } label: {
            VStack(alignment: .leading) {
                Text(video.title)
                Text(subtitle).font(.caption).foregroundStyle(Cinema.silver)
            }
        }
    }

    private func results(_ data: [GuideGroup]) -> some View {
        List {
            if duplicates {
                Text("Identical copies match by file hash. Same-name network files are possible matches only. Nothing is deleted.").font(.caption)
            }
            ForEach(data) { group in
                Section { ForEach(group.rows) { video in row(video) } } header: { Text(group.title) }
            }
        }
    }

    private func analyze() async {
        if duplicates {
            var files = [String: URL]()
            for video in videos {
                if let movie = video.movie { files[video.id] = library.url(movie) }
            }
            groups = await GuideGroup.duplicates(videos, files: files)
        } else { groups = await GuideGroup.seasons(videos) }
    }

    @ViewBuilder private var content: some View {
        if let groups {
            if !groups.isEmpty { results(groups) }
            else if duplicates {
                ContentUnavailableView("No duplicates found", systemImage: "film.stack",
                    description: Text("Only on-device files are compared byte for byte."))
            } else {
                ContentUnavailableView("No episodes found", systemImage: "film.stack",
                    description: Text("Use episode names such as Series S01E03."))
            }
        } else { ProgressView(duplicates ? "Comparing files…" : "Grouping episodes…") }
    }

    var body: some View {
        content.navigationTitle(duplicates ? "Duplicates" : "TV shows")
            .task { await analyze() }
            .sheet(item: $selected) { video in VideoDestination(video: video) }
    }
}

struct PlaylistScreen: View {
    let videos: [LibraryVideo]
    @Binding var presented: Bool
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var cloud: CloudStore
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var preview: Preview
    @State private var first: PlayItem?
    @State private var queue: PlayQueue?
    @State private var failed = false

    private static func sorted(_ videos: [LibraryVideo]) async -> [LibraryVideo] {
        videos.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    var body: some View {
        Group {
            if let first, let queue { Screening(item: first, queue: queue, presented: $presented) }
            else {
                VStack(spacing: 20) {
                    if failed { Text("Couldn’t open the first video. Check the file or reconnect its source.") }
                    else { ProgressView("Starting playlist…") }
                    Button("Close") { presented = false }
                }.padding()
            }
        }.task {
            guard first == nil else { return }
            preview.stop()
            let sorted = await Self.sorted(videos)
            let list = PlayQueue.playlist(sorted, library: library, shares: shares, cloud: cloud, index: index)
            guard let key = list.urls.first, !Task.isCancelled else { failed = true; return }
            do {
                let item = try await list.load(key)
                try Task.checkCancellation()
                queue = list
                first = item
            } catch { failed = true }
        }
    }
}

struct HomeSelection {
    var videos = [LibraryVideo]()
    var recent = [LibraryVideo]()
    var watched: LibraryVideo?
    var related = [LibraryVideo]()
    static func make(_ snapshot: LibrarySnapshot, local: [Movie], shares: [SharedFolder],
                     links: [CloudLink], history: [WatchedVideo]) async -> HomeSelection {
        let all = snapshot.videos(local, shares: shares, links: links)
        let recent = Array(all.sorted { $0.added > $1.added }.prefix(16))
        var selection = HomeSelection(videos: all, recent: recent)
        guard let last = history.first, !Task.isCancelled else { return selection }
        selection.watched = all.first { $0.matches(last) }
        let watched = history.prefix(12)
        var weights = [String: Int]()
        func words(_ title: String) -> Set<String> {
            Set(title.lowercased().split { !$0.isLetter }.filter { $0.count > 3 }.map(String.init))
                .subtracting(["webm","hdtv","bluray","webrip","xvid","hevc","episode","season"])
        }
        for (rank, item) in watched.enumerated() {
            for word in words(item.title) { weights[word, default: 0] += 12 - rank }
        }
        var best = [(LibraryVideo, Int)]()
        for video in all where video.movie?.watched != true {
            if Task.isCancelled { return HomeSelection() }
            var score = words(video.title).reduce(0) { $0 + (weights[$1] ?? 0) }
            if let lead = selection.watched {
                if let source = lead.path, video.path?.source == source.source,
                   video.path?.parts.dropLast() == source.parts.dropLast() { score += 5 }
                if lead.movie?.collection.isEmpty == false && video.movie?.collection == lead.movie?.collection { score += 8 }
            }
            guard score > 0, !history.contains(where: video.matches) else { continue }
            if best.count == 12 && score <= best[11].1 { continue }
            let position = best.firstIndex { $0.1 < score } ?? best.count
            best.insert((video, score), at: position)
            if best.count > 12 { best.removeLast() }
        }
        selection.related = best.map(\.0)
        return selection
    }
}

struct LibraryResults {
    var folders = [LibraryHit]()
    var videos = [LibraryHit]()
    var cloud = [(CloudLink, IndexedPath)]()
    var local = [Movie]()

    static func search(_ query: String, movies: [Movie], hits: [LibraryHit], shares: [SharedFolder],
                       links: [CloudLink], rows: [UUID: [IndexedPath]], labels: [String: String]) async -> LibraryResults {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func matches(_ name: String) -> Bool {
            terms.allSatisfy { name.localizedStandardContains($0) }
        }
        var result = LibraryResults()
        result.folders = shares.filter { matches($0.title) }.map {
            LibraryHit(share: $0, entry: NetworkEntry(url: $0.root, folder: true))
        }
        if terms.isEmpty { result.local = movies; return result }
        let visible = Set(shares.map(\.id))
        for item in hits {
            if Task.isCancelled { return LibraryResults() }
            if visible.contains(item.share.id) && matches(item.entry.name) {
                if item.entry.folder { result.folders.append(item) }
                else { result.videos.append(item) }
            }
        }
        for link in links {
            for item in rows[link.id] ?? [] {
                if Task.isCancelled { return LibraryResults() }
                if matches(item.title) { result.cloud.append((link, item)) }
            }
        }
        result.local = movies.filter {
            !Task.isCancelled && matches([$0.title, $0.collection, $0.tags, labels[$0.id] ?? ""].joined(separator: " "))
        }
        return result
    }
}
