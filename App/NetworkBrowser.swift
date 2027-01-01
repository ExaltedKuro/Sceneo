import SwiftUI
import UniformTypeIdentifiers

struct NetworkBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var preview: Preview
    @StateObject private var temporary = Library(memory: true)
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var shares: SharedFolders
    let saved: SharedFolder?
    @State private var kind: SourceKind
    @State private var share: SharedFolder?
    @State private var remember = true
    @State private var label = ""
    @State private var search = ""
    @State private var started = false

    let initial: [URL]
    let target: URL?
    let onFolder: (SharedFolder, [URL]) -> Void
    let close: (() -> Void)?

    init(saved: SharedFolder? = nil, source: SourceKind = .direct, initial: [URL] = [],
         target: URL? = nil, onFolder: @escaping (SharedFolder, [URL]) -> Void,
         close: (() -> Void)? = nil) {
        self.initial = initial
        self.target = target
        self.onFolder = onFolder
        self.close = close
        self.saved = saved
        _kind = State(initialValue: saved?.kind ?? source)
    }
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var allowHTTP = false
    @State private var encrypted = true
    @State private var connection: NetworkConnection?
    @StateObject private var motion = FolderMotion()
    @State private var folders = [URL]()
    @State private var entries = [NetworkEntry]()
    @State private var active: StreamSelection?
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    @State private var showProgress = false
    @State private var loadingSaved = false
    @State private var staleFolder: URL?
    @State private var generation = UUID()
    @State private var ids = [URL: String]()

    private struct StreamSelection: Identifiable {
        let library: Library
        let movie: Movie
        let stream: NetworkStream
        var id: String { movie.id }
    }

    @AppStorage("autoArtwork") private var autoArtwork = true
    @EnvironmentObject private var downloads: OfflineStore
    @State private var downloadFolder = false
    @State private var showingSearch = false
    @State private var nested = [NetworkEntry]()
    @State private var searching = false

    private var persistent: Bool { kind == .smb || (kind == .dav && address.lowercased().hasPrefix("https://")) }

    private var setup: some View {
        List {
            Section {
                Picker("Source", selection: $kind) {
                    ForEach(SourceKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(saved != nil)
                .onChange(of: kind) { _, _ in reset() }
                TextField(placeholder, text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().disabled(saved != nil)
                if kind != .direct { TextField("Library name (optional)", text: $label) }
            } footer: {
                Text(kind == .direct ? "Use a direct video file link with byte-range support. Playlists and website links aren’t supported." :
                        "Enter a folder address. Sceneo only lists and reads files.")
            }
            Section("Sign in if required") {
                TextField("Username", text: $user)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password)
                if persistent { Toggle("Remember sign-in in Keychain", isOn: $remember) }
                if kind == .dav {
                    Text("For Nextcloud, paste your Files WebDAV URL and use an app password. HTTPS folders can be saved and indexed. Streaming requires byte ranges.")
                }
                if kind == .smb {
                    Toggle("Require SMB 3 encryption", isOn: $encrypted)
                    if !encrypted { Text("This may expose file contents. Only use a trusted network.").foregroundStyle(.orange) }
                } else if address.lowercased().hasPrefix("http://") {
                    Toggle("Allow unencrypted local HTTP", isOn: $allowHTTP)
                    Text("Others on this network could read or modify traffic. Credentials require HTTPS.")
                        .foregroundStyle(.orange)
                }
            }
            Section {
                Button(kind == .direct ? "Stream video" : (persistent && saved == nil ? "Add to Library" : "Connect")) { connect() }
                    .disabled(address.isEmpty)
                if !ids.isEmpty {
                    Button("Clear network session", role: .destructive) { reset() }
                }
            } footer: {
                Text(persistent ? "Sceneo remembers this folder and your progress. Videos stay on the server and stream when opened." : "This session and its progress are temporary.")
            }
        }
    }

    private func gallery(_ server: NetworkConnection) -> some View {
        let visible = search.isEmpty ? entries : (entries + nested).filter { $0.name.localizedStandardContains(search) }
        return VStack(spacing: 0) {
            PreviewBatchButton(extraServer: share == nil ? server : nil)
            if let current = folders.last, staleFolder == current {
                HStack {
                    Text("Showing saved listing. Couldn’t check for changes.")
                    Button("Retry") { browse(server, current) }
                }.font(.caption).padding(.horizontal)
            }
            if showingSearch {
                HStack {
                    TextField("Search this folder and subfolders", text: $search).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    if searching { ProgressView() }
                }.padding(.horizontal)
            }
            if visible.isEmpty {
                ContentUnavailableView(search.isEmpty ? "Empty folder" : "No matches", systemImage: "folder")
            } else {
                TitleGrid(visible, title: { $0.name }, folder: { $0.folder }, motion: motion,
                          location: search.isEmpty ? folders.last?.absoluteString : nil, preload: { nearby in
                    guard autoArtwork, PreviewNetwork.shared.permitted else { return }
                    await Stills.shared.warm(nearby, root: server.root)
                }) { entry in
                    let playable = Self.isVideo(entry.url)
                    Button {
                        if entry.folder { browse(server, entry.url) }
                        else { play(server, entry.url) }
                    } label: {
                        GalleryTile(title: entry.name, icon: entry.folder ? "folder" :
                            (playable ? nil : "doc"),
                            url: entry.url, connection: server, revision: entry.revision)
                    }.disabled(!entry.folder && !playable)
                }.id(search)
            }
        }
        .background { NightBackdrop() }
        .task(id: canRefresh ? ObjectIdentifier(server) : nil) {
            guard canRefresh, let directory = folders.last else { return }
            await watchFolder(directory, on: server)
        }
        .task(id: search.isEmpty) {
            nested = []
            searching = !search.isEmpty
            guard !search.isEmpty, let current = folders.last else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let skipped = await MediaIndex.walk(server, from: current) { rows in
                guard !Task.isCancelled else { return }
                nested.append(contentsOf: rows.filter { $0.url.deletingLastPathComponent().path != current.path })
            }
            if !Task.isCancelled {
                searching = false
                if skipped > 0 { error = "Some folders were inaccessible." }
            }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error { Text(error).foregroundStyle(.red).padding() }
                if downloads.busy {
                    ProgressView(downloads.title, value: downloads.fraction).padding(.horizontal)
                    if downloads.cancellable { Button("Stop download") { downloads.cancel() } }
                } else if !downloads.message.isEmpty { Text(downloads.message).font(.caption) }
                if let connection { gallery(connection) }
                else if saved != nil && (!started || loadingSaved) { NightBackdrop() }
                else { setup }
            }
            .id(folders.last)
            .folderStage(motion, enabled: operation == nil && active == nil && connection != nil) {
                if let connection, folders.count > 1 {
                    browse(connection, folders[folders.count - 2], up: true)
                } else if let close { cancel(); close() }
                else { cancel(); dismiss() }
            }
            .task(id: active == nil && autoArtwork ? entries : []) {
                guard autoArtwork, let connection, active == nil else { return }
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                _ = await Stills.shared.prepare(entries, using: connection)
            }
            .disabled(operation != nil)
            .overlay(alignment: .top) {
                if showProgress {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(connection == nil ? "Connecting…" : "Loading…")
                        Button("Cancel") { cancel() }
                    }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule()).padding(.top, 6)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(folders.count > 1 ? (folders.last?.lastPathComponent ?? "Folder") : (share?.title ?? saved?.title ?? "Network"))
            .task {
                guard !started, let saved else { return }
                started = true
                loadingSaved = true
                label = saved.label
                address = saved.root.absoluteString
                encrypted = saved.encrypted
                remember = saved.remembered
                if saved.needsLogin {
                    guard let login = await shares.login(saved), !Task.isCancelled else {
                        loadingSaved = false
                        return
                    }
                    user = login.user
                    password = login.password
                }
                connect(restoring: true, reuse: index.reusableServer(for: saved))
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let connection, folders.count > 1 {
                        Button("Parent folder", systemImage: "chevron.left") {
                            browse(connection, folders[folders.count - 2], up: true)
                        }.disabled(operation != nil)
                    } else if let close {
                        Button("Libraries", systemImage: "chevron.left") { cancel(); close() }
                    } else { Button("Done") { cancel(); dismiss() } }
                }
                if let connection, let current = folders.last {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Filter", systemImage: "magnifyingglass") {
                            showingSearch.toggle()
                            if !showingSearch { search = "" }
                        }
                        Menu {
                            Button("Save folder videos offline", systemImage: "arrow.down.circle") { downloadFolder = true }
                                .disabled(!entries.contains { !$0.folder && Self.isVideo($0.url) })
                            Button("Refresh", systemImage: "arrow.clockwise") { browse(connection, current) }
                            if let close { Button("Libraries") { cancel(); close() } }
                            else {
                                Button("Done") { cancel(); dismiss() }
                                if saved == nil { Button("Disconnect", role: .destructive) { reset() } }
                            }
                        } label: { Label("Folder options", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .confirmationDialog("Save all \(entries.filter { !$0.folder && Self.isVideo($0.url) }.count) videos in this folder?", isPresented: $downloadFolder, titleVisibility: .visible) {
                Button("Save local copies") {
                    if let connection { downloads.saveFolder(entries, server: connection) }
                }
            } message: { Text("Includes the current folder only. Existing videos will be copied again. Keep Sceneo open and check available storage and data usage.") }
            .interactiveDismissDisabled(operation != nil)
            .fullScreenCover(item: $active) { selection in
                NavigationStack {
                    Details(id: selection.id, stream: selection.stream, temporary: share == nil,
                            queue: nextQueue(selection.stream.source))
                        .toolbar { Button("Done") { active = nil } }
                }.environmentObject(selection.library)
            }
        }
        .preferredColorScheme(.dark)
        .tint(Cinema.lilac)
    }

    nonisolated static func isVideo(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return UTType(filenameExtension: ext)?.conforms(to: .movie) == true ||
            ["mp4", "mov", "m4v", "mkv", "flv", "wmv", "avi", "webm", "mpg", "mpeg", "ts", "m2ts", "3gp"].contains(ext)
    }

    private var placeholder: String {
        switch kind {
        case .direct: return "https://host/video.mp4"
        case .dav: return "https://host/dav/videos/"
        case .smb: return "smb://host/share"
        }
    }

    private func cancel() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        showProgress = false
        loadingSaved = false
    }

    private func reset() {
        cancel()
        share = nil
        search = ""
        label = ""
        connection = nil
        folders = []
        entries = []
        address = ""
        user = ""
        password = ""
        allowHTTP = false
        encrypted = true
        ids = [:]
        temporary.resetMemory()
        error = nil
    }

    private func perform(restoring: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
        cancel()
        error = nil
        loadingSaved = restoring
        let key = generation
        operation = Task { @MainActor in
            let indicator = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled && generation == key { showProgress = true }
            }
            defer {
                indicator.cancel()
                if generation == key {
                    operation = nil
                    loadingSaved = false
                    showProgress = false
                }
            }
            do { try await work() }
            catch {
                guard generation == key, !Task.isCancelled else { return }
                self.error = (error as? ShareError)?.errorDescription ?? (error as? NetworkProblem ?? .connection).errorDescription
            }
        }
    }

    private func newConnection() async throws -> NetworkConnection {
        let server = try NetworkConnection(address: address, kind: kind, user: user,
                                           password: password, allowHTTP: allowHTTP)
        try await server.connect(encrypted: encrypted)
        return server
    }

    private func connect(restoring: Bool = false, reuse: NetworkConnection? = nil) {
        perform(restoring: restoring) {
            var server: NetworkConnection
            if let reuse { server = reuse }
            else if restoring, let saved {
                server = try NetworkConnection(address: address, kind: kind, user: user, password: password)
                server.connectInBackground(encrypted: saved.encrypted)
            } else { server = try await newConnection() }
            try Task.checkCancellation()
            if kind == .direct {
                try await open(server, server.root)
            } else {
                var stack = initial.first == server.root ? initial : [server.root]
                if let target {
                    let rootDepth = server.root.pathComponents.count
                    let parent = target.deletingLastPathComponent()
                    for component in parent.pathComponents.dropFirst(rootDepth) {
                        if let base = stack.last { stack.append(base.appendingPathComponent(component, isDirectory: true)) }
                    }
                }
                let items: [NetworkEntry]
                let directory = stack.last ?? server.root
                do {
                    if let cached = server.cachedListing(directory) {
                        items = cached.rows
                    } else if restoring, let saved, let disk = await FolderCache.shared.load(directory, share: saved) {
                        items = disk
                    } else {
                        do { items = try await server.list(directory) }
                        catch {
                            // A retained SMB socket can expire while the phone sleeps.
                            guard reuse != nil, kind == .smb, !Task.isCancelled else { throw error }
                            server = try await newConnection()
                            items = try await server.list(directory)
                        }
                    }
                } catch {
                    guard stack.count > 1, !Task.isCancelled else { throw error }
                    stack = [server.root]
                    items = try await server.list(server.root)
                }
                try Task.checkCancellation()
                if persistent {
                    if restoring { share = saved }
                    else {
                        share = try shares.save(root: server.root, label: label, encrypted: encrypted,
                                                user: user, password: password, remember: remember)
                    }
                    user = ""
                }
                connection = server
                entries = items
                folders = stack
                password = ""
                if let share {
                    if server !== reuse {
                        index.opened(share, server: server)
                        if autoArtwork && share.kind == .smb {
                            index.refreshSMB(shares, ids: [share.id])
                        }
                    }
                    onFolder(share, stack)
                }
                if let target { try await open(server, target) }
                else if let share, !share.remembered && share.needsLogin {
                    index.scan(shares)
                }
            }
        }
    }

    private func browse(_ server: NetworkConnection, _ url: URL, up: Bool = false) {
        // The Refresh menu passes the current URL and always bypasses the cache.
        if url != folders.last, let cached = server.cachedListing(url) {
            cancel()
            error = nil
            showFolder(server, url, items: cached.rows, up: up)
            return
        }
        perform {
            if url != folders.last, let share, let disk = await FolderCache.shared.load(url, share: share) {
                try Task.checkCancellation()
                showFolder(server, url, items: disk, up: up)
                return
            }
            let (live, items) = try await readFolder(url, on: server)
            try Task.checkCancellation()
            adopt(live, replacing: server)
            showFolder(live, url, items: items, up: up)
        }
    }

    private func readFolder(_ url: URL, on server: NetworkConnection) async throws -> (NetworkConnection, [NetworkEntry]) {
        do { return (server, try await server.list(url)) }
        catch {
            // Cached navigation can be the first use of a socket after sleep.
            guard !Task.isCancelled, let share, share.kind == .smb,
                  share.remembered || !share.needsLogin, shares.items.contains(share) else { throw error }
            let login = await shares.login(share)
            guard !share.needsLogin || login != nil else { throw error }
            try Task.checkCancellation()
            let live = try NetworkConnection(address: share.root.absoluteString, kind: .smb,
                                             user: login?.user ?? "", password: login?.password ?? "")
            try await live.connect(encrypted: share.encrypted)
            try Task.checkCancellation()
            return (live, try await live.list(url))
        }
    }

    private func adopt(_ live: NetworkConnection, replacing previous: NetworkConnection) {
        guard live !== previous, let share, shares.items.contains(share) else { return }
        connection = live
        index.opened(share, server: live)
        if autoArtwork { index.refreshSMB(shares, ids: [share.id]) }
    }

    private func showFolder(_ server: NetworkConnection, _ url: URL, items: [NetworkEntry], up: Bool) {
        staleFolder = nil
        entries = items
        if url != folders.last {
            if up {
                search = motion.leave(folders.removeLast().absoluteString)
            } else {
                motion.enter(url.absoluteString, title: url.lastPathComponent, filter: search)
                search = ""
                var path = [server.root]
                for component in url.pathComponents.dropFirst(server.root.pathComponents.count) {
                    if let parent = path.last { path.append(parent.appendingPathComponent(component, isDirectory: true)) }
                }
                folders = path
            }
            if let share { onFolder(share, folders) }
        }
    }

    private var canRefresh: Bool {
        phase == .active && active == nil && operation == nil
    }

    // The gallery is keyed by folder. SwiftUI cancels this task on navigation,
    // playback or backgrounding. Never disable the grid for a freshness check.
    private func watchFolder(_ directory: URL, on server: NetworkConnection) async {
        func stillVisible() -> Bool {
            !Task.isCancelled && canRefresh && connection === server && folders.last == directory
        }
        while stillVisible() {
            if !FullPlayback.isBusy {
                do {
                    let rows: [NetworkEntry]
                    if let listing = server.cachedListing(directory), !listing.needsRefresh() {
                        rows = listing.rows
                    } else {
                        let (live, updated) = try await readFolder(directory, on: server)
                        guard stillVisible() else { return }
                        adopt(live, replacing: server)
                        rows = updated
                    }
                    staleFolder = nil
                    if entries != rows { entries = rows }
                    if let share { await FolderCache.shared.save(rows, in: directory, share: share) }
                } catch {
                    guard stillVisible() else { return }
                    staleFolder = directory
                }
            }
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    private func nextQueue(_ source: URL) -> PlayQueue? {
        guard let connection, kind != .direct else { return nil }
        let files = (entries + nested).filter {
            !$0.folder && Self.isVideo($0.url) && $0.url.deletingLastPathComponent() == source.deletingLastPathComponent()
        }
        var queue = PlayQueue(files.map(\.url)) { url in
            let stream = try await connection.open(url)
            let library = share.map { Library(share: $0) } ?? Library(memory: true)
            let movie = try library.networkMovie(id: stream.mediaID, title: stream.title)
            return PlayItem(movie: movie, library: library, url: stream.playbackURL, stream: stream)
        }
        queue.directoryRoot = connection.root
        queue.entries = Dictionary(files.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let metadata = queue.entries
        queue.makePreview = { url in
            await Stills.shared.frame(url, connection: connection, revision: metadata[url]?.revision ?? "")
        }
        return queue
    }

    private func play(_ server: NetworkConnection, _ url: URL) {
        perform { try await open(server, url) }
    }

    private func open(_ server: NetworkConnection, _ url: URL) async throws {
        let stream = try await server.open(url)
        try Task.checkCancellation()
        let library = share.map { Library(share: $0) } ?? temporary
        let id = share == nil ? (ids[url] ?? UUID().uuidString) : stream.mediaID
        let movie = try library.networkMovie(id: id, title: stream.title)
        if share == nil { ids[url] = id }
        preview.stop()
        active = StreamSelection(library: library, movie: movie, stream: stream)
    }
}
