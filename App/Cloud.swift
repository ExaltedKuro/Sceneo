import SwiftUI
import UniformTypeIdentifiers
import QuickLook
import SafariServices

// Let the provider own the browser session and keep its credentials outside Sceneo.
private struct DriveWebsite: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let browser = SFSafariViewController(url: url)
        browser.dismissButtonStyle = .done
        browser.preferredControlTintColor = UIColor(Cinema.lilac)
        return browser
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

enum CloudProvider: String, CaseIterable, Identifiable, Codable {
    case google = "Google Drive", mega = "MEGA", proton = "Proton Drive"
    case apple = "iCloud Drive", dropbox = "Dropbox", microsoft = "OneDrive", box = "Box"
    case other = "Other Files location"
    var id: String { rawValue }

    var website: URL? {
        switch self {
        case .proton: return URL(string: "https://drive.proton.me/")
        case .google: return URL(string: "https://drive.google.com/")
        case .mega: return URL(string: "https://mega.nz/login")
        default: return nil
        }
    }

    var store: URL? {
        let code: String
        switch self {
        case .google: code = "507874739"
        case .mega: code = "706857885"
        case .proton: code = "1509667851"
        case .dropbox: code = "327630330"
        case .microsoft: code = "477537958"
        case .box: code = "290853822"
        default: return nil
        }
        return URL(string: "https://apps.apple.com/app/id" + code)
    }
}

struct CloudLink: Codable, Identifiable, Hashable {
    let id: UUID
    let provider: CloudProvider
    let title: String
    let folder: Bool
    let bookmark: Data
    var hidden: Bool? = nil
    var database: URL { SharedFolder.base.appending(path: "cloud-" + id.uuidString + ".sqlite") }
}

// Keep the Files grant alive through Quick Look, previews and full playback.
final class CloudAccess {
    let root: URL
    private let scoped: Bool

    init(_ url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        root = url
        scoped = url.startAccessingSecurityScopedResource()
        if !scoped {
            let inbox = URL.documentsDirectory.appending(path: "Inbox").resolvingSymlinksInPath()
            #if SCENEO_SMOKE && targetEnvironment(simulator)
            if url.resolvingSymlinksInPath().pathComponents.starts(with: URL.temporaryDirectory.resolvingSymlinksInPath().pathComponents) { return }
            #endif
            guard url.resolvingSymlinksInPath().deletingLastPathComponent().pathComponents == inbox.pathComponents else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
    }

    deinit { if scoped { root.stopAccessingSecurityScopedResource() } }

    func link(provider: CloudProvider, folder: Bool, id: UUID = UUID()) throws -> CloudLink {
        let bookmark = try root.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        return CloudLink(id: id, provider: provider, title: root.lastPathComponent, folder: folder, bookmark: bookmark)
    }

    static func restore(_ link: CloudLink) throws -> (CloudAccess, CloudLink?) {
        var stale = false
        let url = try URL(resolvingBookmarkData: link.bookmark, options: [.withoutUI], relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        let access = try CloudAccess(url)
        let renewed = stale || url.lastPathComponent != link.title
        return (access, renewed ? try access.link(provider: link.provider, folder: link.folder, id: link.id) : nil)
    }

    private func contains(_ url: URL) -> Bool {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return url.isFileURL && url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.starts(with: base)
    }

    private func read<T>(_ url: URL, metadata: Bool, body: (URL) throws -> T) throws -> T {
        guard contains(url) else { throw CocoaError(.fileReadNoPermission) }
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: metadata ? .immediatelyAvailableMetadataOnly : .withoutChanges,
                               error: &error) { coordinated in
            result = Result { try body(coordinated) }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    func list(_ directory: URL) throws -> [NetworkEntry] {
        try read(directory, metadata: true) { folder in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
            let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                   options: [.skipsHiddenFiles])
            return urls.compactMap { url in
                guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true,
                      values.isDirectory == true || values.isRegularFile == true else { return nil }
                let revision = "|\(values.fileSize ?? 0)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                return NetworkEntry(url: url, folder: values.isDirectory == true, revision: revision)
            }
        }
    }

    // Never request materialization for an online-only Files placeholder during a library scan.
    func resident(_ file: URL) -> Bool {
        guard contains(file),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                  .fileSizeKey, .fileAllocatedSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0 else { return false }
        if values.isUbiquitousItem == true {
            return values.ubiquitousItemDownloadingStatus == .current || values.ubiquitousItemDownloadingStatus == .downloaded
        }
        return (values.fileAllocatedSize ?? 0) >= size
    }

    func prepare(_ file: URL) throws -> String {
        try read(file, metadata: false) { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
            let path = file.standardizedFileURL.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count)
            let stamp = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            return path.joined(separator: "/") + "|\(values.fileSize ?? 0)|\(stamp)"
        }
    }
}

@MainActor final class CloudStore: ObservableObject {
    @Published private(set) var allLocations = [CloudLink]()
    @Published var error: String?
    private let index: URL
    private var readable = true

    init(index: URL = SharedFolder.base.appending(path: "cloud-links.json")) {
        self.index = index
        do {
            var base = index.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try base.setResourceValues(values)
            if FileManager.default.fileExists(atPath: index.path) {
                allLocations = try JSONDecoder().decode([CloudLink].self, from: Data(contentsOf: index))
            }
        } catch {
            readable = false
            self.error = "Unlock your device and reopen Sceneo to access saved locations."
        }
    }

    private func write(_ next: [CloudLink]) throws {
        guard readable else { throw CocoaError(.fileReadNoPermission) }
        try JSONEncoder().encode(next).write(to: index, options: [.atomic, .completeFileProtection])
        allLocations = next
    }

    func save(_ link: CloudLink) throws {
        try write([link] + allLocations.filter { $0.id != link.id })
    }

    func forget(_ link: CloudLink) {
        do {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let file = URL(fileURLWithPath: link.database.path + suffix)
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
            try write(allLocations.filter { $0.id != link.id })
            WatchHistory.shared.remove(share: link.id)
            Task { await IndexDisk.shared.remove(link.id) }
        } catch { self.error = "Couldn’t remove this location. Close its player and try again." }
    }
    var links: [CloudLink] { allLocations.filter { $0.hidden != true } }

    func setHidden(_ hidden: Bool, id: UUID) {
        var next = allLocations
        guard let i = next.firstIndex(where: { $0.id == id }) else { return }
        next[i].hidden = hidden
        do { try write(next) }
        catch { self.error = "Unable to change visibility." }
    }

}

struct CloudSelection: Identifiable {
    let id = UUID()
    let provider: CloudProvider
    let folder: Bool
    var saved: CloudLink?
    var picked: URL?
    var remember = true

    var target: IndexedPath?

    init(_ link: CloudLink, target: IndexedPath? = nil) {
        self.target = target
        provider = link.provider
        folder = link.folder
        saved = link
    }

    init(_ url: URL, provider: CloudProvider, folder: Bool, remember: Bool) {
        self.provider = provider
        self.folder = folder
        picked = url
        self.remember = remember
    }
}

struct CloudLinks: View {
    @EnvironmentObject private var cloud: CloudStore
    @State private var selection: CloudSelection?
    @State private var removing: CloudLink?
    var filter = ""
    var showPreviews = false

    var body: some View {
        let links = cloud.links.filter { filter.isEmpty || ($0.title + " " + $0.provider.rawValue).localizedStandardContains(filter) }
        if !links.isEmpty {
            Section("Saved cloud locations") {
                ForEach(links) { link in
                    Button { selection = CloudSelection(link) } label: {
                        HStack(spacing: 12) {
                            if showPreviews && !link.folder {
                                SearchThumbnail(source: .cloud(link, IndexedPath(source: link.id, parts: [], folder: false, revision: "")))
                            } else {
                                Image(systemName: link.folder ? "folder.fill" : "doc.fill").foregroundStyle(Cinema.lilac)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(link.title).font(.headline).lineLimit(2)
                                Text(link.provider.rawValue).font(.caption).foregroundStyle(Cinema.silver)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }.buttonStyle(.plain)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Forget", role: .destructive) { removing = link }
                    }
                    .contextMenu { Button("Forget location", role: .destructive) { removing = link } }
                }
            }
            .sheet(item: $selection) { CloudBrowser(selection: $0) }
            .confirmationDialog("Forget this location and its playback data?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible,
                presenting: removing) { link in
                Button("Forget location", role: .destructive) { cloud.forget(link) }
            } message: { _ in Text("Your provider’s files stay where they are.") }
        }
    }
}

struct CloudHub: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var cloud: CloudStore

    var body: some View {
        NavigationStack {
            List {
                if let error = cloud.error { Text(error).foregroundStyle(Cinema.gold) }
                CloudLinks()
                Section("Direct sign-in") {
                    NavigationLink {
                        NetworkBrowser(source: .dav, onFolder: { _, _ in })
                    } label: {
                        Label("Nextcloud or HTTPS WebDAV", systemImage: "cloud.badge.key.fill")
                    }
                }
                Section {
                    ForEach(CloudProvider.allCases) { provider in
                        NavigationLink {
                            ProviderSetup(provider: provider)
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: provider == .other ? "folder.fill" : "cloud.fill")
                                    .foregroundStyle(Cinema.lilac).frame(width: 38, height: 38)
                                    .background(Cinema.purple.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                                Text(provider.rawValue).font(.headline)
                            }.padding(.vertical, 2)
                        }
                    }
                } header: { Text("Cloud services") } footer: {
                    Text("Sceneo uses locations enabled in Apple Files. Sign in with your provider and choose which items Sceneo can access.")
                }
            }
            .scrollContentBackground(.hidden).background { NightBackdrop() }
            .navigationTitle("Cloud storage")
            .toolbar { Button("Done") { dismiss() } }
        }.preferredColorScheme(.dark).tint(Cinema.lilac)
    }
}

private struct ProviderSetup: View {
    let provider: CloudProvider
    @State private var websiteOpen = false
    @State private var picker = false
    @State private var folder = true
    @State private var remember = true
    @State private var selection: CloudSelection?
    @State private var error = false

    var body: some View {
        List {
            if let website = provider.website {
                Section {
                    Button("Open " + provider.rawValue + " on the web", systemImage: "safari") { websiteOpen = true }
                        .sheet(isPresented: $websiteOpen) { DriveWebsite(url: website).ignoresSafeArea() }
                } header: { Text("Browse with your provider") } footer: {
                    Text("Sign in and browse on the provider’s website. This keeps your account separate from Sceneo. To use Sceneo’s player, select a video through Files below.")
                }
            }
            if provider == .google || provider == .mega {
                Section {
                    NavigationLink { DirectDriveView(provider: provider) } label: {
                        Label("Sign in to " + provider.rawValue, systemImage: "person.crop.circle")
                    }
                } header: { Text("Direct connection") } footer: { Text("Requires an app registration. You can also connect through Files below.") }
            }
            if let store = provider.store {
                Section("Sign in with your provider") {
                    Link(destination: store) {
                        Label("Get or open \(provider.rawValue)", systemImage: "arrow.up.right.square")
                    }
                    Text("Sign in inside the provider app. In Files, go to Browse → ••• → Edit and turn on \(provider.rawValue).")
                    Text("Return here and pick \(provider.rawValue) under Browse → Locations.")
                        .foregroundStyle(Cinema.silver)
                }
            } else {
                Section { Text("Choose \(provider == .apple ? "iCloud Drive" : "your provider") under Browse → Locations in the Files picker.") }
            }
            Section {
                Button("Choose a folder", systemImage: "folder.badge.plus") { folder = true; picker = true }
                Button("Open a file", systemImage: "doc") { folder = false; picker = true }
                Toggle("Remember this location", isOn: $remember)
            } header: { Text("Access through Files") } footer: {
                Text("Some services allow individual files only. Your provider may download or cache files when opened. Remembering a location saves a bookmark and playback data on this device.")
            }
            Section {
                Text("If the service is missing, use its app to share a video to Sceneo or save it to Files first.")
            }
        }
        .scrollContentBackground(.hidden).background { NightBackdrop() }
        .navigationTitle(provider.rawValue).navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picker, allowedContentTypes: folder ? [.folder] : [.data]) { result in
            switch result {
            case .success(let url):
                selection = CloudSelection(url, provider: provider, folder: folder, remember: remember)
            case .failure: error = true
            }
        }
        .alert("The provider couldn’t open this location.", isPresented: $error) { Button("OK") {} }
        .sheet(item: $selection) { CloudBrowser(selection: $0) }
    }
}

struct CloudBrowser: View {
    let selection: CloudSelection
    @EnvironmentObject private var mediaIndex: MediaIndex
    @State private var sessionID = UUID()
    @EnvironmentObject private var cloud: CloudStore
    @Environment(\.dismiss) private var dismiss
    @State private var access: CloudAccess?
    @State private var link: CloudLink?
    @StateObject private var motion = FolderMotion()
    @State private var stack = [URL]()
    @State private var entries = [NetworkEntry]()
    @State private var video: Video?
    @State private var document: URL?
    @State private var search = ""
    @State private var loading = true
    @State private var failure: String?
    @State private var warning: String?
    @State private var operation: Task<Void, Never>?

    private struct Video: Identifiable {
        let id: String
        let url: URL
        let library: Library
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                if let warning { Text(warning).font(.footnote).foregroundStyle(Cinema.gold).padding(.horizontal) }
                if let failure {
                    ContentUnavailableView {
                        Label("Location unavailable", systemImage: "icloud.slash")
                    } description: { Text(failure) } actions: {
                        Button("Try again") { run { try await connect() } }.buttonStyle(CinemaButton())
                    }
                } else if loading && stack.isEmpty {
                    ProgressView("Opening in Files…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if selection.folder {
                    grid
                } else {
                    ContentUnavailableView {
                        Label(access?.root.lastPathComponent ?? "File", systemImage: "doc")
                    } actions: {
                        Button("Open again") {
                            if let access { run { try await open(access.root, using: access, saved: link) } }
                        }.buttonStyle(CinemaButton())
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { NightBackdrop() }
            .disabled(loading)
            .overlay { if loading && !stack.isEmpty { ProgressView().padding().background(.regularMaterial, in: Circle()) } }
            .folderStage(motion, enabled: !loading && video == nil && document == nil) {
                if stack.count > 1 { browse(Array(stack.dropLast())) }
                else { dismiss() }
            }
            .navigationTitle(stack.last?.lastPathComponent ?? selection.provider.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if stack.count > 1 {
                        Button("Back", systemImage: "chevron.left") { browse(Array(stack.dropLast())) }
                            .disabled(loading)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !stack.isEmpty {
                        Button("Refresh", systemImage: "arrow.clockwise") { browse(stack) }.disabled(loading)
                    }
                    Button("Done") { operation?.cancel(); dismiss() }
                }
            }
            .task { if access == nil && operation == nil { run { try await connect() } } }
            .onDisappear {
                if video == nil && document == nil {
                    operation?.cancel()
                    if link == nil { mediaIndex.closeDrive(sessionID) }
                }
            }
            .quickLookPreview($document)
            .fullScreenCover(item: $video) { item in
                NavigationStack {
                    Details(id: item.id, temporary: true, external: item.url, sourceLabel: selection.provider.rawValue, queue: nextQueue)
                        .toolbar { Button("Done") { video = nil } }
                }.environmentObject(item.library)
            }
        }.preferredColorScheme(.dark).tint(Cinema.lilac)
    }

    private var grid: some View {
        let visible = search.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(search) }
        return VStack {
            PreviewBatchButton(session: link == nil ? sessionID : nil, temporaryFiles: link == nil ? access : nil)
            TextField("Filter this folder", text: $search).textFieldStyle(.roundedBorder)
                .autocorrectionDisabled().padding(.horizontal)
            if visible.isEmpty {
                ContentUnavailableView(entries.isEmpty ? "Empty folder" : "No matches", systemImage: "folder")
            } else {
                TitleGrid(visible, title: { $0.name }, folder: { $0.folder }, motion: motion,
                          location: search.isEmpty ? stack.last?.absoluteString : nil) { entry in
                    Button {
                        if entry.folder { browse(stack + [entry.url]) }
                        else if let access { run { try await open(entry.url, using: access, saved: link) } }
                    } label: {
                        if !entry.folder, NetworkBrowser.isVideo(entry.url), let access {
                            let parts = Array(entry.url.standardizedFileURL.pathComponents.dropFirst(access.root.standardizedFileURL.pathComponents.count))
                            let row = IndexedPath(source: link?.id ?? sessionID, parts: parts, folder: false, revision: entry.revision)
                            GalleryTile(title: entry.name, icon: nil, url: row.artwork, poster: true)
                        } else {
                            GalleryTile(title: entry.name, icon: entry.folder ? "folder" :
                                (NetworkBrowser.isVideo(entry.url) ? "play.rectangle.fill" : "doc"), url: entry.url)
                        }
                    }
                }.id(stack.last)
            }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        operation?.cancel()
        loading = true
        failure = nil
        operation = Task { @MainActor in
            defer { if !Task.isCancelled { loading = false; operation = nil } }
            do { try await work() }
            catch {
                guard !Task.isCancelled else { return }
                failure = "Check your connection and sign in to the provider. If access changed, choose the location again in Files."
            }
        }
    }

    private func connect() async throws {
        let input = selection
        let (grant, candidate) = try await Task.detached(priority: .userInitiated) { () throws -> (CloudAccess, CloudLink?) in
            if let saved = input.saved {
                let (access, renewed) = try CloudAccess.restore(saved)
                return (access, renewed ?? saved)
            }
            guard let url = input.picked else { throw CocoaError(.fileReadUnknown) }
            let access = try CloudAccess(url)
            let bookmark = input.remember ? (try? access.link(provider: input.provider, folder: input.folder)) : nil
            return (access, bookmark)
        }.value
        try Task.checkCancellation()
        access = grant
        if let target = input.target, let saved = input.saved, target.source == saved.id, saved.folder {
            let url = try target.url(in: grant.root)
            let parent = target.folder ? url : url.deletingLastPathComponent()
            try await show(parent == grant.root ? [grant.root] : [grant.root, parent], using: grant)
            link = saved
            if !target.folder { try await open(url, using: grant, saved: saved) }
            return
        }
        if selection.folder { try await show([grant.root], using: grant) }
        let prepared = input.folder ? nil : try await Task.detached(priority: .userInitiated) {
            try grant.prepare(grant.root)
        }.value
        try Task.checkCancellation()
        var stored = candidate
        if let candidate, candidate != input.saved {
            do { try cloud.save(candidate) } catch { stored = nil }
        }
        if input.remember && stored == nil { warning = "This location can only be opened for this session." }
        link = stored
        if let prepared { try present(grant.root, key: prepared, saved: stored) }
    }

    private func browse(_ path: [URL]) {
        guard let access else { return }
        run { try await show(path, using: access) }
    }

    private func show(_ path: [URL], using access: CloudAccess) async throws {
        guard let directory = path.last else { return }
        let result = try await Task.detached(priority: .userInitiated) { try access.list(directory) }.value
        try Task.checkCancellation()
        if let previous = stack.last, path.count < stack.count {
            search = motion.leave(previous.absoluteString)
        } else if !stack.isEmpty && path.count > stack.count {
            motion.enter(directory.absoluteString, title: directory.lastPathComponent, filter: search)
            search = ""
        }
        stack = path
        entries = result
    }

    private func open(_ url: URL, using access: CloudAccess, saved: CloudLink?) async throws {
        let key = try await Task.detached(priority: .userInitiated) { try access.prepare(url) }.value
        try Task.checkCancellation()
        try present(url, key: key, saved: saved)
    }

    private var nextQueue: PlayQueue? {
        guard let access, selection.folder else { return nil }
        var queue = PlayQueue(entries.filter { !$0.folder && NetworkBrowser.isVideo($0.url) }.map(\.url)) { url in
            let key = try await Task.detached { try access.prepare(url) }.value
            let library = Library(memory: link == nil, cloud: link)
            let movie = try library.networkMovie(id: key, title: url.lastPathComponent)
            if let link {
                let parts = Array(url.standardizedFileURL.pathComponents.dropFirst(access.root.standardizedFileURL.pathComponents.count))
                library.cloudItem = IndexedPath(source: link.id, parts: parts, folder: false,
                    revision: entries.first(where: { $0.url == url })?.revision ?? "")
            }
            return PlayItem(movie: movie, library: library, url: url)
        }
        let revisions = Dictionary(entries.map { ($0.url, $0.revision) }, uniquingKeysWith: { a, _ in a })
        let scope = link?.id ?? sessionID
        queue.poster = { url in
            let parts = Array(url.standardizedFileURL.pathComponents.dropFirst(access.root.standardizedFileURL.pathComponents.count))
            return IndexedPath(source: scope, parts: parts, folder: false, revision: revisions[url] ?? "").artwork
        }
        queue.makePreview = { url in
            let parts = Array(url.standardizedFileURL.pathComponents.dropFirst(access.root.standardizedFileURL.pathComponents.count))
            let row = IndexedPath(source: scope, parts: parts, folder: false, revision: revisions[url] ?? "")
            guard await Task.detached(priority: .utility, operation: { access.resident(url) }).value,
                  !Task.isCancelled else { return nil }
            return await Stills.shared.frame(url, cloud: row)
        }
        return queue
    }

    private func present(_ url: URL, key: String, saved: CloudLink?) throws {
        if NetworkBrowser.isVideo(url) {
            let library = Library(memory: saved == nil, cloud: saved)
            let movie = try library.networkMovie(id: key, title: url.lastPathComponent)
            if let saved, let access {
                let parts = Array(url.standardizedFileURL.pathComponents.dropFirst(access.root.standardizedFileURL.pathComponents.count))
                let revision = entries.first(where: { $0.url == url })?.revision ?? selection.target?.revision ?? ""
                let row = IndexedPath(source: saved.id, parts: parts, folder: false, revision: revision)
                library.cloudItem = row
                Task(priority: .utility) {
                    defer { withExtendedLifetime(access) {} }
                    _ = await Stills.shared.frame(url, cloud: row)
                }
            }
            video = Video(id: movie.id, url: url, library: library)
        } else if QLPreviewController.canPreview(url as NSURL) {
            document = url
        } else {
            warning = "Quick Look can’t preview this file type."
        }
    }
}
