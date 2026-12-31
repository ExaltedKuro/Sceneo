import SwiftUI

struct LibraryHit: Identifiable {
    let share: SharedFolder
    let entry: NetworkEntry
    var id: String { share.id.uuidString + entry.url.absoluteString }

    var stack: [URL] {
        var result = [share.root]
        let directory = entry.folder ? entry.url : entry.url.deletingLastPathComponent()
        for name in directory.pathComponents.dropFirst(share.root.pathComponents.count) {
            guard let parent = result.last else { break }
            result.append(parent.appendingPathComponent(name, isDirectory: true))
        }
        return result
    }
}

@MainActor final class MediaIndex: ObservableObject {
    @Published private(set) var hits = [LibraryHit]()
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var unavailable = [SharedFolder]()
    @Published private(set) var preparing = false
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private var indexed = Set<UUID>()
    private var sessions = [UUID: WeakSession]()

    private final class WeakSession {
        weak var server: NetworkConnection?
        init(_ server: NetworkConnection) { self.server = server }
    }

    func opened(_ folder: SharedFolder, server: NetworkConnection) {
        sessions[folder.id] = WeakSession(server)
        indexed.remove(folder.id)
        unavailable.removeAll { $0.id == folder.id }
    }

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        running = false
        preparing = false
        status = "Stopped"
    }

    func remove(_ id: UUID) {
        if running { cancel() }
        sessions[id] = nil
        indexed.remove(id)
        hits.removeAll { $0.share.id == id }
        unavailable.removeAll { $0.id == id }
    }

    static func walk(_ server: NetworkConnection, from root: URL,
                     visit: ([NetworkEntry]) async -> Void) async -> Int {
        var pending = [root]
        var visited = Set<URL>()
        var failed = 0
        while let directory = pending.popLast(), !Task.isCancelled {
            while FullPlayback.isBusy && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)) }
            guard !Task.isCancelled, visited.insert(directory).inserted else { continue }
            do {
                let rows = try await server.list(directory)
                try Task.checkCancellation()
                await visit(rows)
                for entry in rows where entry.folder {
                    if entry.url.pathComponents.count - root.pathComponents.count < 128 {
                        pending.append(entry.url)
                    } else { failed += 1 }
                }
            } catch { failed += 1 }
        }
        return failed
    }

    func scan(_ shares: SharedFolders, local: [URL] = [], artwork: Bool = false, refresh: Bool = false) {
        guard !running else { return }
        let targets = shares.items.filter { refresh || artwork || !indexed.contains($0.id) }
        guard !targets.isEmpty || artwork else { return }
        running = true
        preparing = artwork
        status = artwork ? "Preparing thumbnails…" : "Searching folders…"
        unavailable = []
        let token = UUID()
        generation = token
        job = Task {
            var prepared = 0
            var videos = 0
            var failures = 0
            if artwork {
                videos = local.count
                prepared = await Stills.shared.prepare(local.map { NetworkEntry(url: $0, folder: false) }, using: nil)
            }
            for folder in targets {
                guard generation == token else { return }
                status = "Scanning \(folder.title)…"
                do {
                    let server: NetworkConnection
                    if let existing = sessions[folder.id]?.server { server = existing }
                    else {
                        let login = await shares.login(folder)
                        if folder.needsLogin && login == nil { throw NetworkProblem.permission }
                        server = try NetworkConnection(address: folder.root.absoluteString, kind: .smb,
                            user: login?.user ?? "", password: login?.password ?? "")
                        try await server.connect(encrypted: folder.encrypted)
                    }
                    guard generation == token else { return }
                    hits.removeAll { $0.share.id == folder.id }
                    var batch = [LibraryHit]()
                    let errors = await Self.walk(server, from: folder.root) { rows in
                        guard self.generation == token else { return }
                        let media = rows.filter { $0.folder || NetworkBrowser.isVideo($0.url) }
                        batch.append(contentsOf: media.map { LibraryHit(share: folder, entry: $0) })
                        if batch.count >= 100 {
                            self.hits.append(contentsOf: batch)
                            batch.removeAll(keepingCapacity: true)
                        }
                        if artwork {
                            videos += media.filter { !$0.folder }.count
                            prepared += await Stills.shared.prepare(media, using: server)
                            if self.generation == token { self.status = "\(prepared) thumbnails ready" }
                        }
                    }
                    guard generation == token else { return }
                    hits.append(contentsOf: batch)
                    if errors == 0 { indexed.insert(folder.id) }
                    else { failures += errors; unavailable.append(folder); indexed.remove(folder.id) }
                } catch {
                    guard generation == token else { return }
                    failures += 1
                    unavailable.append(folder)
                    indexed.remove(folder.id)
                }
            }
            guard generation == token else { return }
            status = artwork ? "\(prepared) of \(videos) thumbnails ready" : "\(hits.count) network items indexed"
            if failures > 0 { status += " · \(failures) inaccessible locations" }
            preparing = false
            running = false
            job = nil
        }
    }
}

struct LibrarySearch: View {
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var cloud: CloudStore
    @State private var query = ""
    @State private var selected: LibraryHit?
    let open: (SharedFolder, [URL]) -> Void

    private func matches(_ name: String, _ terms: [Substring]) -> Bool {
        terms.allSatisfy { name.localizedStandardContains(String($0)) }
    }

    var body: some View {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
        let roots = shares.items.filter { matches($0.title, terms) }.map {
            LibraryHit(share: $0, entry: NetworkEntry(url: $0.root, folder: true))
        }
        let remote = terms.isEmpty ? [] : index.hits.filter { matches($0.entry.name, terms) }
        let folders = roots + remote.filter { $0.entry.folder }
        let local = library.movies.filter { matches([$0.title, $0.collection, $0.tags].joined(separator: " "), terms) }
        let videos = remote.filter { !$0.entry.folder }
        List {
            CloudLinks(filter: query)
            if !shares.items.isEmpty {
                HStack {
                    if index.running { ProgressView() }
                    Text(index.status.isEmpty ? "Search saved libraries and local videos" : index.status)
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if index.running { Button("Stop") { index.cancel() } }
                    else { Button("Refresh") { index.scan(shares, refresh: true) } }
                }
                ForEach(index.unavailable) { folder in
                    Button("Reconnect to \(folder.title)") {
                        selected = LibraryHit(share: folder, entry: NetworkEntry(url: folder.root, folder: true))
                    }
                }
            }
            if !folders.isEmpty { Section("Folders") { remoteRows(folders) } }
            if !local.isEmpty {
                Section("On device") {
                    ForEach(local) { movie in
                        NavigationLink { Details(id: movie.id) } label: {
                            HStack {
                                Artwork(url: library.url(movie)).frame(width: 88, height: 50).clipShape(RoundedRectangle(cornerRadius: 8))
                                Text(movie.title)
                            }
                        }
                    }
                }
            }
            if !videos.isEmpty { Section("Network videos") { remoteRows(videos) } }
            if folders.isEmpty && local.isEmpty && videos.isEmpty && !index.running && !cloud.links.contains(where: { query.isEmpty || ($0.title + " " + $0.provider.rawValue).localizedStandardContains(query) }) {
                ContentUnavailableView.search(text: query)
            }
        }
        .scrollContentBackground(.hidden)
        .background { NightBackdrop() }
        .searchable(text: $query, prompt: "Videos, folders, collections or tags")
        .task(id: terms.isEmpty) {
            if !terms.isEmpty { index.scan(shares) }
        }
        .sheet(item: $selected, onDismiss: { if !terms.isEmpty { index.scan(shares) } }) { hit in
            NetworkBrowser(saved: hit.share, initial: hit.entry.folder ? hit.stack : [],
                           target: hit.entry.folder ? nil : hit.entry.url, onFolder: open)
        }
    }

    private func remoteRows(_ rows: [LibraryHit]) -> some View {
        ForEach(rows) { hit in
            Button { selected = hit } label: {
                HStack {
                    Image(systemName: hit.entry.folder ? "folder.fill" : "play.rectangle.fill")
                    VStack(alignment: .leading) {
                        Text(hit.entry.url == hit.share.root ? hit.share.title : hit.entry.name).foregroundStyle(.primary)
                        Text(hit.share.title + " · " + hit.entry.url.deletingLastPathComponent().path)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
    }
}

struct ViewingSettings: View {
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @AppStorage("autoArtwork") private var automatic = true
    @AppStorage("fillScreen") private var fill = true
    @AppStorage("landscapePlayback") private var landscape = true
    @AppStorage("doubleTapSeek") private var taps = true
    @AppStorage("swipeVolume") private var swipes = true
    @AppStorage("hideDelay") private var delay = 4
    @AppStorage("captionSize") private var captionSize = 20.0
    @AppStorage("captionTop") private var top = false
    @AppStorage("captionYellow") private var yellow = false
    @State private var clearing = false

    var body: some View {
        Section("Video player") {
            Toggle("Landscape on iPhone", isOn: $landscape)
            Toggle("Fill screen (crop edges)", isOn: $fill)
            Toggle("Double-tap to skip or pause", isOn: $taps)
            Toggle("Swipe up or down for player volume", isOn: $swipes)
            Picker("Hide controls", selection: $delay) {
                Text("Manually").tag(0)
                ForEach([3, 4, 6, 10], id: \.self) { Text("After \($0)s").tag($0) }
            }
        }
        Section("External subtitles") {
            Slider(value: $captionSize, in: 12...36, step: 1) { Text("Text size") }
            Text("Subtitle preview").font(.system(size: captionSize)).foregroundStyle(yellow ? .yellow : .white)
            Toggle("Place at top", isOn: $top)
            Toggle("Yellow text", isOn: $yellow)
        }
        Section {
            Toggle("Prepare whole folders on open", isOn: $automatic)
            if index.running {
                Button("Stop scan") { index.cancel() }
            } else {
                Button("Prepare all thumbnails") {
                    index.scan(shares, local: library.movies.map { library.url($0) }, artwork: true)
                }
                Button("Refresh search index") { index.scan(shares, refresh: true) }
                Button("Clear library thumbnails", role: .destructive) { clearing = true }
            }
            if !index.status.isEmpty { Text(index.status).font(.footnote) }
            ForEach(index.unavailable) { folder in Text("Check access to \(folder.title)").font(.caption) }
        } header: { Text("Library and storage") } footer: {
            Text("Keep Sceneo open to prepare all videos on this device and in saved SMB folders. This reads video ranges over the network and keeps still images on your device. History covers are stored separately.")
        }
        .confirmationDialog("Remove saved library thumbnails?", isPresented: $clearing) {
            Button("Clear thumbnails", role: .destructive) { Task { await Stills.shared.clear() } }
        }
    }
}
