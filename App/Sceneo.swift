import SwiftUI
import UniformTypeIdentifiers

@MainActor final class Library: ObservableObject {
    private(set) var revision = 0
    @Published var movies = [Movie]() { didSet { revision &+= 1 } }
    @Published var error: String?
    @Published var importing = false
    #if SCENEO_SMOKE && targetEnvironment(simulator)
    @Published var sampleDetails: Movie?
    @Published var sampleCloud = false
    var measuredSample: VideoTiming?
    #endif
    private(set) var catalog: Catalog?
    private let folder = URL.applicationSupportDirectory.appending(path: "Sceneo")

    private let memory: Bool
    private let network: Bool
    private let shareID: UUID?
    var cloudItem: IndexedPath?

    func lastRuntime(_ id: String) -> Double? {
        guard !memory else { return nil }
        return WatchHistory.shared.items.first { $0.movieID == id && $0.shareID == shareID }?.duration
    }

    func recordPlayback(_ id: String, stream: NetworkStream?) {
        guard !UserDefaults.standard.bool(forKey: "privatePlayback"), !memory, !network || shareID != nil, let movie = movies.first(where: { $0.id == id }),
              (shareID == nil || cloudItem != nil) == (stream == nil) else { return }
        WatchHistory.shared.record(movie, share: shareID, remote: stream?.source, stream: stream, cloud: cloudItem)
    }
    init(memory: Bool = false, share: SharedFolder? = nil, cloud: CloudLink? = nil) {
        shareID = share?.id ?? cloud?.id
        network = memory || share != nil || cloud != nil
        self.memory = memory
        if let database = share?.database ?? cloud?.database {
            catalog = try? Catalog(path: database.path)
            return
        }
        if memory { resetMemory(); return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let db = try Catalog(path: folder.appending(path: "library.sqlite").path)
            movies = try db.list()
            catalog = db
            cleanRemovedFiles()
        } catch { self.error = "Unable to open the library. Check available storage and restart Sceneo." }
    }

    func resetMemory() {
        guard memory else { return }
        movies = []
        catalog = try? Catalog(path: ":memory:")
    }

    func networkMovie(id: String, title: String) throws -> Movie {
        guard network, let catalog else { throw NetworkProblem.connection }
        if let existing = try catalog.movie(id: id) {
            movies = [existing]
            return existing
        }
        try catalog.add(id: id, title: title)
        guard let movie = try catalog.movie(id: id) else { throw NetworkProblem.connection }
        movies = [movie]
        return movie
    }

    func url(_ movie: Movie) -> URL { folder.appending(path: movie.id) }

    private func cleanRemovedFiles() {
        guard let catalog else { return }
        do {
            for id in try catalog.pendingRemovals() {
                guard let url = Catalog.importedURL(id, in: folder) else { continue }
                do {
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    guard attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                    try FileManager.default.removeItem(at: url)
                } catch let failure as CocoaError where failure.code == .fileReadNoSuchFile || failure.code == .fileNoSuchFile {
                    // A previous cleanup may have finished just before termination.
                }
                try catalog.acknowledgeRemoval(id)
            }
        } catch { self.error = "Storage cleanup is pending. Sceneo will retry next launch." }
    }

    func remove(_ movie: Movie) {
        guard let catalog, Catalog.importedURL(movie.id, in: folder) != nil else {
            error = "Could not verify the imported file."
            return
        }
        do {
            try catalog.removeCopy(movie.id)
            WatchHistory.shared.remove(local: movie.id)
            Task { await Stills.shared.removeLocal(movie.id) }
            movies.removeAll { $0.id == movie.id }
            cleanRemovedFiles()
        } catch { self.error = "Could not remove this movie." }
    }

    func adopt(_ staged: URL, title: String) throws {
        let id = UUID().uuidString + "." + staged.pathExtension
        guard !network, let catalog, var file = Catalog.importedURL(id, in: folder) else { throw NetworkProblem.response }
        try FileManager.default.moveItem(at: staged, to: file)
        do {
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try file.setResourceValues(flags)
            try catalog.add(id: id, title: title)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        movies = try catalog.list()
    }

    func add(_ source: URL) async {
        guard let catalog, !importing else { return }
        importing = true
        defer { importing = false }
        let id = UUID().uuidString + "." + source.pathExtension
        guard let destination = Catalog.importedURL(id, in: folder) else {
            error = "Choose a video with a standard file extension."
            return
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                let granted = source.startAccessingSecurityScopedResource()
                defer { if granted { source.stopAccessingSecurityScopedResource() } }
                var file = destination
                do {
                    try FileManager.default.copyItem(at: source, to: file)
                    var options = URLResourceValues()
                    options.isExcludedFromBackup = true
                    try file.setResourceValues(options)
                } catch {
                    try? FileManager.default.removeItem(at: file)
                    throw error
                }
            }.value
            do { try catalog.add(id: id, title: source.deletingPathExtension().lastPathComponent) }
            catch { try? FileManager.default.removeItem(at: destination); throw error }
            movies = try catalog.list()
        } catch { self.error = "Import failed. Check file access and available space." }
    }

    func save(_ time: Double, _ id: String, duration: Double? = nil) {
        guard let catalog else { return }
        do {
            try catalog.save(time, id: id, session: .playback)
            if !memory, !network || shareID != nil, let duration, duration.isFinite, duration > 0 {
                WatchHistory.shared.checkpoint(id, share: shareID, time: time, duration: duration)
            }
            if let index = movies.firstIndex(where: { $0.id == id }), movies[index].position != time {
                movies[index].position = time
            }
        } catch { self.error = "Could not save playback progress." }
    }

    func update(_ action: (Catalog) throws -> Void) {
        guard let catalog else { return }
        do {
            try action(catalog)
            if network, let id = movies.first?.id { movies = try [catalog.movie(id: id)].compactMap { $0 } }
            else { movies = try catalog.list() }
        } catch { self.error = "Could not update the library." }
    }

    func favorite(_ movie: Movie) {
        guard let catalog else { return }
        do {
            try catalog.toggle(movie.id)
            if network, let id = movies.first?.id { movies = try [catalog.movie(id: id)].compactMap { $0 } }
            else { movies = try catalog.list() }
        } catch { self.error = "Could not update favorites." }
    }
}

@main struct SceneoApp: App {
    @UIApplicationDelegateAdaptor(PlaybackOrientationDelegate.self) private var orientationDelegate
    @StateObject private var cloud = CloudStore()
    @StateObject private var saved = SavedTitles()
    @StateObject private var index = MediaIndex()
    @StateObject private var shares = SharedFolders()
    @StateObject private var library: Library
    @StateObject private var downloads: OfflineStore
    init() {
        _ = PreviewNetwork.shared
        let local = Library()
        SyncEngine.shared.register(local)
        _library = StateObject(wrappedValue: local)
        _downloads = StateObject(wrappedValue: OfflineStore(local))
    }
    @StateObject private var preview = Preview()
    var body: some SwiftUI.Scene {
        WindowGroup {
            PrivateScene {
            Root().environment(\.previewRevision, index.previewRevision).environmentObject(downloads).environmentObject(cloud).environmentObject(saved).environmentObject(index).environmentObject(shares).environmentObject(library).environmentObject(preview)
                .overlay { ExperienceOverlay() }
                .preferredColorScheme(.dark).tint(Cinema.lilac)
                .task(id: shares.items) { await saved.reload(shares.items) }
                #if SCENEO_SMOKE && targetEnvironment(simulator)
                .task {
                    if ProcessInfo.processInfo.arguments.contains("--sceneo-smoke") {
                        await SimulatorCheck.run(library: library, preview: preview)
                    }
                }
                #endif
            }
        }
    }
}

enum SectionID: String, CaseIterable, Identifiable {
    case home = "Home", library = "Library", search = "Search", saved = "My List", settings = "Settings"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: return "house"
        case .library: return "film.stack"
        case .search: return "magnifyingglass"
        case .saved: return "bookmark"
        case .settings: return "gearshape"
        }
    }
}

struct Root: View {
    @Environment(\.scenePhase) private var syncPhase
    @EnvironmentObject private var cloud: CloudStore
    @AppStorage("autoIndex") private var autoIndex = true
    @State private var wasBackgrounded = false
    @State private var unified = true
    @EnvironmentObject var library: Library
    @Environment(\.horizontalSizeClass) var width
    @State private var selection: SectionID? = .home
    @State private var picker = false
    @State private var network = false
    @State private var clouds = false
    @State private var incoming: CloudSelection?
    @State private var addingSMB = false
    @EnvironmentObject private var shares: SharedFolders
    @AppStorage("activeFolder") private var folderID = ""
    @State private var path = [URL]()
    @State private var replay: WatchedVideo?

    @State private var browserID = UUID()

    private func selectFolder(_ folder: SharedFolder, _ stack: [URL]) {
        remember(folder, stack)
        browserID = UUID()
    }

    private func remember(_ folder: SharedFolder, _ stack: [URL]) {
        folderID = folder.id.uuidString
        path = stack
    }

    private var networkShelf: some View {
        FolderShelf(open: { remember($0, [$0.root]) }, add: { addingSMB = true })
    }
    @AppStorage("audioLanguage") private var audioLanguage = ""
    @AppStorage("subtitleLanguage") private var subtitleLanguage = ""
    @AppStorage("autoplayNext") private var autoplay = false
    @AppStorage("skipSeconds") private var skipSeconds = 15
    @AppStorage("profile") private var profile = AnalysisProfile.automatic.rawValue
    @AppStorage("previewLength") private var length = 30
    @AppStorage("threePartPreview") private var montage = true
    @EnvironmentObject private var index: MediaIndex
    @AppStorage("autoArtwork") private var autoArtwork = true
    @AppStorage("libraryFilter") private var filter = "All"
    @State private var collection = ""

    private var filtered: [Movie] {
        let result = library.movies.filter { movie in
            guard collection.isEmpty || movie.collection == collection else { return false }
            switch filter {
            case "Watchlist": return movie.queued
            case "Watched": return movie.watched
            case "Unwatched": return !movie.watched
            case "Favorites": return movie.favorite
            default: return true
            }
        }
        return result
    }

    @State private var showSources = false
    @State private var addAfterSources = false

    private var libraryPage: some View {
        let visible = unified ? [] : filtered
        return VStack(spacing: 0) {
            Picker("Library", selection: $unified) {
                Text("All videos").tag(true)
                Text("Sources & imports").tag(false)
            }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
            PreviewBatchButton()
            if unified {
                AllVideos()
            } else if library.movies.isEmpty {
                List { CloudLinks(); cloudButton; networkShelf; importButton }.scrollContentBackground(.hidden)
            } else {
                HStack {
                    Button("Network", systemImage: "folder") { showSources = true }
                    Button("Cloud", systemImage: "cloud") { clouds = true }
                    Spacer()
                    Menu {
                        Picker("Show", selection: $filter) {
                            ForEach(["All", "Watchlist", "Watched", "Unwatched", "Favorites"], id: \.self) { Text($0) }
                        }
                        Picker("Collection", selection: $collection) {
                            Text("All collections").tag("")
                            ForEach(Set(library.movies.map(\.collection)).subtracting([""]).sorted(), id: \.self) { Text($0) }
                        }
                    } label: { Label(filter, systemImage: "line.3.horizontal.decrease.circle") }
                }.padding(.horizontal).padding(.vertical, 8)
                if visible.isEmpty {
                    ContentUnavailableView("No matching videos", systemImage: "film")
                } else {
                    TitleGrid(visible, title: { $0.title }, location: "device/" + filter + collection) { movie in
                        NavigationLink { Details(id: movie.id) } label: {
                            GalleryTile(title: movie.title, icon: nil, url: library.url(movie), favorite: movie.favorite)
                        }
                    }
                }
            }
        }
        .background { NightBackdrop() }
        .task(id: autoArtwork ? library.movies.map(\.id) : []) {
            guard autoArtwork else { return }
            _ = await Stills.shared.prepare(library.movies.map { NetworkEntry(url: library.url($0), folder: false) }, using: nil)
        }
        .sheet(isPresented: $showSources, onDismiss: {
            if addAfterSources { addAfterSources = false; addingSMB = true }
        }) {
            NavigationStack {
                List {
                    FolderShelf(open: { folder in
                        showSources = false
                        remember(folder, [folder.root])
                    }, add: { addAfterSources = true; showSources = false })
                }.navigationTitle("Network libraries")
                    .toolbar { Button("Done") { showSources = false } }
            }
        }
        .onChange(of: library.movies.map(\.collection)) { _, names in
            if !names.contains(collection) { collection = "" }
        }
    }

    @AppStorage("automatic") private var automatic = true
    var body: some View {
        Group {
            if width == .regular && UIDevice.current.userInterfaceIdiom != .phone {
                NavigationSplitView {
                    List(SectionID.allCases, selection: $selection) { section in
                        NavigationLink(value: section) { Label(section.rawValue, systemImage: section.icon) }
                    }.navigationTitle("Sceneo")
                } detail: { destination(selection ?? .home).id(selection) }
            } else {
                TabView(selection: $selection) {
                    ForEach(SectionID.allCases) { section in
                        destination(section).tag(Optional(section)).tabItem { Label(section.rawValue, systemImage: section.icon) }
                    }
                }
            }
        }
        .task(id: library.movies.map(\.id)) { await index.trackImports(library.movies.map(\.id)) }
        .task(id: shares.items.map(\.id) + cloud.links.map(\.id)) {
            await index.configure(shares, links: cloud.links, automatic: autoIndex, previews: autoArtwork)
        }
        .onChange(of: autoIndex) { _, enabled in
            if enabled { index.scan(shares, refresh: true, automaticSMB: autoArtwork) }
        }
        .onChange(of: syncPhase) { _, phase in
            if phase == .background { wasBackgrounded = true }
            if phase == .active {
                index.foreground(shares, refresh: wasBackgrounded && autoIndex && autoArtwork)
                wasBackgrounded = false
            }
        }
        .onChange(of: shares.items) { previous, current in
            for old in previous where !current.contains(old) { index.remove(old.id) }
        }
        .task(id: syncPhase) {
            if syncPhase == .active && SyncEngine.shared.automatic {
                await SyncEngine.shared.run(library, scheduled: true)
            }
        }
        .onAppear { WatchHistory.shared.migrate(library, shares: shares.items) }
        #if SCENEO_SMOKE && targetEnvironment(simulator)
        .sheet(isPresented: $library.sampleCloud) { CloudHub() }
        .sheet(item: $library.sampleDetails) { movie in
            NavigationStack {
                Details(id: movie.id).toolbar { Button("Done") { library.sampleDetails = nil } }
            }
        }
        #endif
        .sheet(isPresented: $clouds) { CloudHub() }
        .sheet(item: $incoming) { CloudBrowser(selection: $0) }
        .onOpenURL { url in
            guard url.isFileURL, NetworkBrowser.isVideo(url) else { return }
            incoming = CloudSelection(url, provider: .other, folder: false, remember: false)
        }
        .sheet(isPresented: $network) { NetworkBrowser(onFolder: selectFolder) }
        .sheet(isPresented: $addingSMB) { NetworkBrowser(source: .smb, onFolder: selectFolder) }
        .sheet(item: $replay) { video in
            if let folder = shares.items.first(where: { $0.id == video.shareID }) {
                NetworkBrowser(saved: folder, target: video.remote, onFolder: selectFolder)
            }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.movie] + ["mkv","webm","avi","flv","ts","wmv"].compactMap { UTType(filenameExtension: $0) }) { result in
            switch result {
            case .success(let source): Task { await library.add(source) }
            case .failure: library.error = "Could not open the selected video."
            }
        }
        .alert("Sceneo", isPresented: Binding(get: { library.error != nil },
            set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }

    @ViewBuilder private func destination(_ section: SectionID) -> some View {
        if section == .library, let folder = shares.items.first(where: { $0.id.uuidString == folderID }) {
            NetworkBrowser(saved: folder, initial: path, onFolder: remember, close: {
                folderID = ""
                path = []
            }).id(browserID)
        } else { page(section) }
    }

    private var homePage: some View {
        WatchShelf(history: .shared, open: { replay = $0 }, browse: { selection = .library }, choose: { folder in
            selectFolder(folder, [folder.root])
            selection = .library
        }, addShare: { addingSMB = true }, addLocal: { picker = true }, addCloud: { clouds = true })
    }

    func page(_ section: SectionID) -> some View {
        NavigationStack {
            Group {
                switch section {
                case .settings:
                    Form {
                        Section("Playback") {
                            Toggle("Automatically play next video", isOn: $autoplay)
                            Picker("Preferred audio", selection: $audioLanguage) {
                                Text("Automatic").tag("")
                                ForEach(["ar","zh","en","fr","de","hi","it","ja","ko","pt","es"], id: \.self) { code in
                                    Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                                }
                            }
                            Picker("Embedded subtitles", selection: $subtitleLanguage) {
                                Text("Automatic").tag("")
                                Text("Off").tag("off")
                                ForEach(["ar","zh","en","fr","de","hi","it","ja","ko","pt","es"], id: \.self) { code in
                                    Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                                }
                            }
                            Picker("Skip interval", selection: $skipSeconds) {
                                ForEach([5,10,15,30,60], id: \.self) { Text("\($0) seconds").tag($0) }
                            }
                        }
                        NavigationLink { ResourcePanel() } label: {
                            Label("Performance & storage", systemImage: "gauge.with.dots.needle.67percent")
                        }
                        PrivacySettings()
                        NavigationLink("Visual search & device transfer") { DeviceTools() }
                        ViewingSettings()
                        Toggle("Automatic muted previews", isOn: $automatic)
                        Toggle("Three-part previews", isOn: $montage)
                        if montage {
                            Text("Three clips of up to 10 seconds each. Sceneo leaves 10% at each end, capped at two minutes.").font(.caption)
                        } else {
                            Picker("Single scene length", selection: $length) {
                                ForEach([10, 20, 30], id: \.self) { Text("\($0) seconds").tag($0) }
                            }
                            Picker("Scene ranking", selection: $profile) {
                                ForEach(AnalysisProfile.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                            }
                        }
                        Text("Scene selection runs on this device. Imported videos are copied into Sceneo and excluded from device backups.")
                    }.scrollContentBackground(.hidden).background { NightBackdrop() }
                case .saved:
                    MyList(open: { replay = $0 })
                case .search:
                    LibrarySearch(open: selectFolder)
                default:
                    if section == .library {
                        libraryPage
                    } else {
                        homePage
                    }
                }
            }
            .navigationTitle(section == .home ? "" : section.rawValue)
            .navigationBarTitleDisplayMode(section == .home ? .inline : .large)
            .toolbarBackground(Cinema.ink, for: .navigationBar, .tabBar)
            .toolbar {
                if section == .home { ToolbarItem(placement: .principal) { SceneoMark() } }
                if section == .home || section == .library {
                    ToolbarItem(placement: .topBarLeading) { networkButton }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            cloudButton
                            Button("Add SMB folder", systemImage: "folder.badge.plus") { addingSMB = true }
                            Button("WebDAV or video URL", systemImage: "network") { network = true }
                            importButton
                        } label: { Label("Add source", systemImage: "plus") }
                    }
                }
            }
        }
    }

    var cloudButton: some View {
        Button("Cloud storage", systemImage: "cloud.fill") { clouds = true }
    }

    var networkButton: some View {
        Button { network = true } label: { Label("Network", systemImage: "network") }
    }

    var importButton: some View {
        Button { picker = true } label: {
            if library.importing { ProgressView() } else { Label("Import video", systemImage: "plus") }
        }.disabled(library.importing)
    }

}

struct Details: View {
    let id: String
    var stream: NetworkStream? = nil
    var temporary = false
    var external: URL? = nil
    var sourceLabel: String? = nil
    var queue: PlayQueue? = nil
    @EnvironmentObject private var library: Library
    @State private var replacement: PlayItem?
    @State private var deviceQueue: PlayQueue?

    var body: some View {
        let activeStream = replacement?.stream ?? stream
        let file = external == nil ? nil : (replacement?.url ?? external)
        let current = replacement?.movie.id ?? id
        VideoDetails(id: current, stream: activeStream, temporary: temporary, external: file,
                     sourceLabel: sourceLabel, queue: queue ?? deviceQueue, change: { replacement = $0 })
            .environmentObject(replacement?.library ?? library)
            .id(current)
            .task(id: library.revision) {
                guard stream == nil && external == nil && queue == nil else { return }
                let sorted = await GridOrder.make(library.movies.map { GridLabel(title: $0.title, folder: false) })
                guard !Task.isCancelled, sorted.rows.count == library.movies.count else { return }
                deviceQueue = PlayQueue.device(library, order: sorted.rows.map(\.index))
            }
    }
}

private struct VideoDetails: View {
    let id: String
    let stream: NetworkStream?
    let temporary: Bool
    let external: URL?
    let sourceLabel: String?
    let queue: PlayQueue?
    let change: (PlayItem) -> Void
    @State private var selectedURL: URL?
    @State private var selectionFailed = false
    @State private var trayFrame = CGRect.zero
    @State private var viewport: CGFloat = 720
    @State private var token = UUID()
    @State private var playing = false
    @Environment(\.dismiss) var dismiss
    @State private var removing = false
    @State private var organizing = false
    @State private var collection = ""
    @State private var tags = ""
    @State private var opened = false
    @EnvironmentObject var library: Library
    @EnvironmentObject var preview: Preview
    @Environment(\.scenePhase) var phase
    @AppStorage("automatic") private var automatic = true

    @EnvironmentObject private var saved: SavedTitles
    @EnvironmentObject private var shares: SharedFolders
    @State private var still: CGImage?

    private func start(_ movie: Movie, _ url: URL, refresh: Bool = false, media: PreviewMedia? = nil) {
        preview.start(url, token: token, title: movie.title, catalog: temporary ? nil : library.catalog,
                      stream: stream, refresh: refresh, media: media, lightweight: external != nil)
    }

    private func stage(_ movie: Movie, _ url: URL) -> some View {
        let mine = preview.owner == token
        return Color.black.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if mine, let player = preview.player {
                    PreviewSurface(player: player)
                        .accessibilityLabel(preview.muted ? "Muted preview" : "Preview with sound")
                } else {
                    ZStack {
                        if let still { Image(decorative: still, scale: 1).resizable().scaledToFill() }
                        else if stream == nil && external == nil { Artwork(url: url) }
                        else { Dusk() }
                        Color.black.opacity(0.28)
                        if mine && preview.selecting { ProgressView("Selecting a scene…") }
                        else {
                            Button { start(movie, url) } label: {
                                Label("Preview", systemImage: "play.fill").font(.subheadline.bold())
                                    .padding(.horizontal, 18).padding(.vertical, 12)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if mine && (preview.selecting || preview.player != nil) {
                    HStack(spacing: 4) {
                        if preview.player != nil {
                            Button { preview.toggleMute(token) } label: {
                                Label(preview.muted ? "Unmute preview" : "Mute preview",
                                      systemImage: preview.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .frame(width: 40, height: 40)
                            }
                        }
                        Button { preview.stop(token) } label: {
                            Label("Stop preview", systemImage: "xmark").frame(width: 40, height: 40)
                        }
                    }.labelStyle(.iconOnly).buttonStyle(.plain).background(.black.opacity(0.65), in: Capsule()).padding(10)
                }
            }
            .modifier(ArtworkFrame(radius: 22))
            .task(id: id) {
                if let stream {
                    let revision = String(id.dropFirst(stream.source.absoluteString.count))
                    let entry = NetworkEntry(url: stream.source, folder: false, revision: revision)
                    still = await Stills.shared.savedImage(entry, root: stream.root)
                } else if external == nil { still = await Stills.shared.frame(url) }
            }
    }

    private func videoRow(_ queue: PlayQueue, current: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("More videos").font(.headline)
                if selectedURL != nil { ProgressView().controlSize(.small) }
                Spacer()
                if let i = queue.urls.firstIndex(of: current) {
                    Text("\(i + 1) of \(queue.urls.count)").font(.caption.monospacedDigit()).foregroundStyle(Cinema.gold)
                }
            }
            VideoStrip(queue: queue, current: current, details: true) { url in
                if url != current { selectedURL = url }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(token)) } action: { trayFrame = $0 }
        .task(id: selectedURL) {
            guard let target = selectedURL else { return }
            do {
                let next = try await queue.load(target)
                guard !Task.isCancelled, !playing, target == selectedURL else { return }
                preview.stop(token)
                change(next)
            } catch {
                if !Task.isCancelled { selectionFailed = true; selectedURL = nil }
            }
        }
        .alert("Couldn’t open this video", isPresented: $selectionFailed) { Button("OK") {} }
    }

    private func action(_ title: String, _ symbol: String, selected: Bool = false,
                        run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title3.weight(.medium))
                    .foregroundStyle(selected ? Cinema.gold : Cinema.silver)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(Cinema.silver)
            }.frame(maxWidth: .infinity, minHeight: 68)
                .background(Cinema.panel, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @State private var runtime: Double?
    @State private var measuring = true

    private func playbackAction(_ movie: Movie) -> some View {
        let timing = VideoTiming(duration: runtime ?? library.lastRuntime(movie.id), position: movie.position)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if let duration = timing.duration {
                    Label(VideoTiming.label(duration), systemImage: "clock")
                        .accessibilityLabel("Runtime \(VideoTiming.label(duration))")
                } else if measuring {
                    ProgressView().controlSize(.small)
                    Text("Reading duration…")
                } else {
                    Label("Duration unavailable", systemImage: "clock")
                }
                Spacer()
                if timing.position > 0 {
                    Text("Paused at \(Duration.seconds(timing.position).formatted(.time(pattern: .hourMinuteSecond)))")
                        .monospacedDigit()
                }
            }.font(.subheadline).foregroundStyle(Cinema.silver)
            if timing.position > 0, let fraction = timing.fraction {
                ProgressView(value: fraction).tint(Cinema.gold).accessibilityLabel("Playback progress")
            }
            Button {
                preview.stop()
                selectedURL = nil
                playing = true
            } label: {
                HStack(spacing: 10) {
                    Label(timing.position > 0 ? "Resume" : "Play", systemImage: "play.fill")
                    if let detail = timing.buttonDetail {
                        Text("·").accessibilityHidden(true)
                        Text(detail).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                }.frame(maxWidth: .infinity)
            }.buttonStyle(CinemaButton())
        }
    }

    private func options(_ movie: Movie) -> some View {
        HStack(alignment: .top, spacing: 8) {
            action("Watchlist", movie.queued ? "bookmark.fill" : "bookmark", selected: movie.queued) {
                library.update { try $0.queue(id) }
                if stream != nil { Task { await saved.reload(shares.items) } }
            }
            action("Favorite", movie.favorite ? "heart.fill" : "heart", selected: movie.favorite) {
                library.favorite(movie)
                if stream != nil { Task { await saved.reload(shares.items) } }
            }
            if stream == nil {
                action("Organize", "folder.badge.plus") {
                    collection = movie.collection
                    tags = movie.tags
                    organizing = true
                }
            }
        }
        .alert("Organize video", isPresented: $organizing) {
            TextField("Collection", text: $collection)
            TextField("Tags", text: $tags)
            Button("Save") {
                library.update {
                    try $0.organize(id, collection: collection.trimmingCharacters(in: .whitespacesAndNewlines),
                                    tags: tags.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    var body: some View {
        if let movie = library.movies.first(where: { $0.id == id }) {
            let url = external ?? stream?.playbackURL ?? library.url(movie)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    stage(movie, url)
                    if preview.owner == token && !preview.selecting && preview.player == nil && !preview.message.isEmpty {
                        Text(preview.message).font(.footnote).foregroundStyle(Cinema.silver)
                    }
                    HStack {
                        if let sourceLabel { Label(sourceLabel, systemImage: "cloud") }
                        else {
                            Label(stream == nil ? "On device" : (temporary ? "Network stream" : (stream?.root.lastPathComponent ?? "SMB")),
                                  systemImage: stream == nil ? "internaldrive" : "network")
                        }
                        if movie.watched { Label("Watched", systemImage: "checkmark.circle.fill") }
                    }.font(.caption.bold()).foregroundStyle(Cinema.gold)
                    Text(movie.title).font(.system(.title, design: .rounded, weight: .bold)).textSelection(.enabled)
                    if !movie.collection.isEmpty || !movie.tags.isEmpty {
                        Text([movie.collection, movie.tags].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                            .font(.subheadline).foregroundStyle(Cinema.silver)
                    }
                    playbackAction(movie)
                    if let queue, queue.urls.count > 1 {
                        videoRow(queue, current: stream?.source ?? url)
                            .padding(.top, min(280, max(108, viewport * 0.30)))
                    }
                    MediaFacts(title: movie.title, url: url, stream: stream)
                    if let stream { OfflineAction(stream: stream) }
                    else if let external { CloudCopy(url: external) }
                    if !temporary { options(movie) }
                    if stream == nil && external == nil {
                        Menu {
                            Button(movie.watched ? "Mark unwatched" : "Mark watched and clear progress") {
                                library.update { try $0.watched(!movie.watched, id: id) }
                            }
                            Button("Reanalyze video", systemImage: "wand.and.stars") { start(movie, url, refresh: true) }
                            Button("Remove from Sceneo", role: .destructive) { removing = true }
                        } label: { Label("More options", systemImage: "ellipsis.circle").padding(.vertical, 8) }
                        .confirmationDialog("Remove this imported copy?", isPresented: $removing, titleVisibility: .visible) {
                            Button("Remove copy and progress", role: .destructive) {
                                preview.stop(token)
                                library.remove(movie)
                                if !library.movies.contains(where: { $0.id == id }) { dismiss() }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This deletes the Sceneo copy, bookmarks and progress. The original in Files stays where it is.")
                        }
                    }
                }.frame(maxWidth: 760).padding(18).frame(maxWidth: .infinity)
            }
            .background {
                NightBackdrop()
                if let still { Image(decorative: still, scale: 1).resizable().scaledToFill().blur(radius: 40).opacity(0.23).allowsHitTesting(false) }
            }.clipped()
            .navigationBarTitleDisplayMode(.inline)
            .coordinateSpace(name: token)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            .swipeBack(enabled: !playing && !organizing, excluding: trayFrame) { dismiss() }
            .task(id: id) {
                guard !opened else { return }
                let source = PreviewMedia(url, stream: stream)
                let duration = await source.runtime()
                guard !Task.isCancelled else { source.remote?.cancel(); return }
                runtime = duration
                measuring = false
                #if SCENEO_SMOKE && targetEnvironment(simulator)
                if library.sampleDetails?.id == id {
                    library.measuredSample = VideoTiming(duration: duration, position: movie.position)
                }
                #endif
                if automatic && phase == .active && !playing && preview.owner != token {
                    start(movie, url, media: source)
                } else { source.remote?.cancel() }
                opened = true
            }
            .onChange(of: phase) { _, value in if value != .active { preview.stop(token) } }
            .onDisappear { preview.stop(token) }
            .fullScreenCover(isPresented: $playing) {
                Screening(item: PlayItem(movie: movie, library: library, url: url, stream: stream),
                          queue: queue ?? (external == nil && stream == nil ? PlayQueue.device(library) : nil), presented: $playing)
            }
        }
    }
}
