import SwiftUI
import UniformTypeIdentifiers

@MainActor final class Library: ObservableObject {
    @Published var movies = [Movie]()
    @Published var error: String?
    @Published var importing = false
    private(set) var catalog: Catalog?
    private let folder = URL.applicationSupportDirectory.appending(path: "Sceneo")

    private let memory: Bool
    private let network: Bool
    private let shareID: UUID?

    func recordPlayback(_ id: String, stream: NetworkStream?) {
        guard !memory, let movie = movies.first(where: { $0.id == id }),
              (shareID == nil) == (stream == nil) else { return }
        WatchHistory.shared.record(movie, share: shareID, remote: stream?.source, stream: stream)
    }
    init(memory: Bool = false, share: SharedFolder? = nil) {
        shareID = share?.id
        network = memory || share != nil
        self.memory = memory
        if let share {
            catalog = try? Catalog(path: share.database.path)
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
            movies.removeAll { $0.id == movie.id }
            cleanRemovedFiles()
        } catch { self.error = "Could not remove this movie." }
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

    func save(_ time: Double, _ id: String) {
        guard let catalog else { return }
        do {
            try catalog.save(time, id: id, session: .playback)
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
    @StateObject private var shares = SharedFolders()
    @StateObject private var library = Library()
    @StateObject private var preview = Preview()
    var body: some SwiftUI.Scene {
        WindowGroup {
            Root().environmentObject(shares).environmentObject(library).environmentObject(preview)
                .preferredColorScheme(.dark).tint(Color(red: 0.70, green: 0.56, blue: 1))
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

enum SectionID: String, CaseIterable, Identifiable {
    case home = "Home", library = "Library", search = "Search", downloads = "Downloads", settings = "Settings"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: return "house"
        case .library: return "film.stack"
        case .search: return "magnifyingglass"
        case .downloads: return "arrow.down.circle"
        case .settings: return "gearshape"
        }
    }
}

struct Root: View {
    @EnvironmentObject var library: Library
    @Environment(\.horizontalSizeClass) var width
    @State private var selection: SectionID? = .home
    @State private var picker = false
    @State private var network = false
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
    @AppStorage("skipSeconds") private var skipSeconds = 10
    @AppStorage("profile") private var profile = AnalysisProfile.automatic.rawValue
    @AppStorage("previewLength") private var length = 20
    @State private var query = ""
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
        let visible = filtered
        return VStack(spacing: 0) {
            if library.movies.isEmpty {
                List { networkShelf; importButton }
            } else {
                HStack {
                    Button("Network libraries", systemImage: "folder") { showSources = true }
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
                    TitleGrid(visible, title: { $0.title }) { movie in
                        NavigationLink { Details(id: movie.id) } label: {
                            GalleryTile(title: movie.title, icon: nil, url: library.url(movie))
                        }
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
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
            if width == .regular {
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
        .onAppear { WatchHistory.shared.migrate(library, shares: shares.items) }
        .sheet(isPresented: $network) { NetworkBrowser(onFolder: selectFolder) }
        .sheet(isPresented: $addingSMB) { NetworkBrowser(source: .smb, onFolder: selectFolder) }
        .sheet(item: $replay) { video in
            if let folder = shares.items.first(where: { $0.id == video.shareID }) {
                NetworkBrowser(saved: folder, target: video.remote, onFolder: selectFolder)
            }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.movie]) { result in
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
        WatchShelf(history: .shared, open: { replay = $0 }, browse: { selection = .library })
    }

    func page(_ section: SectionID) -> some View {
        NavigationStack {
            Group {
                switch section {
                case .settings:
                    Form {
                        Section("Playback") {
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
                        Toggle("Automatic muted previews", isOn: $automatic)
                        Picker("Preview length", selection: $length) {
                            ForEach([10, 20, 30, 60], id: \.self) { Text("\($0) seconds").tag($0) }
                        }
                        Picker("Scene ranking", selection: $profile) {
                            ForEach(AnalysisProfile.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                        }
                        Text("Scene selection runs on this device. Imported videos are copied into Sceneo and excluded from device backups.")
                    }
                case .downloads:
                    ContentUnavailableView("Downloads unavailable", systemImage: section.icon,
                        description: Text("To stream without downloading, open Network from Home or Library."))
                case .search:
                    let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                    let matches = library.movies.filter { movie in
                        terms.allSatisfy { term in
                            [movie.title, movie.collection, movie.tags].contains { $0.localizedStandardContains(term) }
                        }
                    }
                    List { rows(matches) }.searchable(text: $query, prompt: "Title, collection, or tag")
                        .overlay { if matches.isEmpty { ContentUnavailableView.search(text: query) } }
                default:
                    if section == .library {
                        libraryPage
                    } else {
                        homePage
                    }
                }
            }
            .navigationTitle(section == .home ? "Sceneo" : section.rawValue)
            .toolbar {
                if section == .home || section == .library {
                    ToolbarItem(placement: .topBarLeading) { networkButton }
                    ToolbarItem(placement: .primaryAction) { importButton }
                }
            }
        }
    }

    var networkButton: some View {
        Button { network = true } label: { Label("Network", systemImage: "network") }
    }

    var importButton: some View {
        Button { picker = true } label: {
            if library.importing { ProgressView() } else { Label("Import video", systemImage: "plus") }
        }.disabled(library.importing)
    }

    func rows(_ movies: [Movie]) -> some View {
        ForEach(movies) { movie in
            NavigationLink {
                Details(id: movie.id)
            } label: {
                HStack {
                    Artwork(url: library.url(movie)).frame(width: 136, height: 77)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .overlay(alignment: .topTrailing) {
                            if movie.favorite { Image(systemName: "heart.fill").foregroundStyle(.pink).padding(5) }
                        }
                    VStack(alignment: .leading) {
                        Text(movie.title).font(.headline)
                        if movie.watched { Label("Watched", systemImage: "checkmark.circle").font(.caption) }
                        if !movie.collection.isEmpty { Text(movie.collection).font(.caption) }
                        if movie.position > 0 {
                            Text(Duration.seconds(movie.position).formatted(.time(pattern: .hourMinuteSecond)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.vertical, 6)
            }
        }
    }
}

struct Details: View {
    let id: String
    var stream: NetworkStream? = nil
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

    var body: some View {
        if let movie = library.movies.first(where: { $0.id == id }) {
            let url = stream?.playbackURL ?? library.url(movie)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Color.black.aspectRatio(16/9, contentMode: .fit).overlay {
                        if preview.owner == token, let player = preview.player {
                            PreviewSurface(player: player).accessibilityLabel(preview.muted ? "Muted preview" : "Preview with sound")
                        } else {
                            Text(preview.owner == token ? preview.message : "Sceneo").foregroundStyle(.white)
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 16))
                    if stream != nil { Label("Streaming from SMB", systemImage: "network").font(.caption.bold()).foregroundStyle(.secondary) }
                    Text(movie.title).font(.title.bold())
                    Button {
                        preview.stop()
                        playing = true
                    } label: {
                        Label(movie.position > 0 ? "Resume" : "Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                    if stream == nil {
                    Button {
                        library.favorite(movie)
                    } label: {
                        Label(movie.favorite ? "Remove from favorites" : "Add to favorites",
                              systemImage: movie.favorite ? "heart.fill" : "heart")
                    }
                    Button(movie.queued ? "Remove from watchlist" : "Add to watchlist") {
                        library.update { try $0.queue(id) }
                    }
                    Button(movie.watched ? "Mark unwatched" : "Mark watched and clear progress") {
                        library.update { try $0.watched(!movie.watched, id: id) }
                    }
                    Button("Edit collection and tags") {
                        collection = movie.collection
                        tags = movie.tags
                        organizing = true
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
                    if preview.owner == token && (preview.player != nil || preview.selecting) {
                        if preview.player != nil {
                            Button {
                                preview.toggleMute(token)
                            } label: {
                                Label(preview.muted ? "Unmute preview" : "Mute preview",
                                      systemImage: preview.muted ? "speaker.wave.2" : "speaker.slash")
                            }
                        }
                        Button("Stop preview") { preview.stop(token) }
                    } else {
                        Button("Preview scene") { preview.start(url, token: token, title: movie.title, catalog: library.catalog, stream: stream) }
                        if stream == nil { Button("Reanalyze video") { preview.start(url, token: token, title: movie.title, catalog: library.catalog, stream: stream, refresh: true) } }
                    }
                    if stream == nil {
                    Button("Remove from Sceneo", role: .destructive) { removing = true }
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
                }.padding()
            }
            .onAppear {
                if !opened && automatic && phase == .active { preview.start(url, token: token, title: movie.title, catalog: library.catalog, stream: stream) }
                opened = true
            }
            .onChange(of: phase) { _, value in if value != .active { preview.stop(token) } }
            .onDisappear { preview.stop(token) }
            .fullScreenCover(isPresented: $playing) { FullPlayer(movie: movie, url: url, stream: stream) }
        }
    }
}
