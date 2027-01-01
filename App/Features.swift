import BackgroundTasks
import SwiftUI
import LocalAuthentication
import Vision
import CryptoKit
import UniformTypeIdentifiers

@MainActor final class PrivacyState: ObservableObject {
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "screenLock")
    @Published private(set) var unlocked = !UserDefaults.standard.bool(forKey: "screenLock")
    @Published var message = ""
    @Published private(set) var checking = false
    private var context: LAContext?

    func lock() {
        context?.invalidate()
        context = nil
        if enabled { unlocked = false }
    }

    func verify(setting: Bool? = nil) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let auth = LAContext()
        context = auth
        do {
            guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Access your Sceneo library"),
                  context === auth else { return }
            if let setting {
                UserDefaults.standard.set(setting, forKey: "screenLock")
                enabled = setting
            }
            message = ""
            unlocked = true
        } catch { message = "Authentication cancelled or unavailable. Check your device passcode and try again." }
    }
}

struct PrivateScene<Content: View>: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var privacy = PrivacyState()
    @ViewBuilder var content: () -> Content
    var body: some View {
        Group {
            if privacy.unlocked { content().environmentObject(privacy) }
            else {
                VStack(spacing: 24) {
                    SceneoMark()
                    Button("Unlock Sceneo", systemImage: "lock.open") {
                        Task { await privacy.verify() }
                    }.buttonStyle(CinemaButton()).disabled(privacy.checking)
                    Text(privacy.message).font(.footnote)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity).background { NightBackdrop() }
            }
        }
        .onChange(of: phase) { _, next in if next == .background { privacy.lock() } }
        .background(SnapshotCover(visible: phase != .active && privacy.enabled))
        .preferredColorScheme(.dark)
    }
}

// Presentations can sit above the root view. Cover the host window as well.
private struct SnapshotCover: UIViewRepresentable {
    let visible: Bool
    final class Anchor: UIView {
        let shield = UIView()
        var covered = false
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        func apply() {
            guard covered, let window else { shield.removeFromSuperview(); return }
            shield.backgroundColor = .black
            shield.frame = window.bounds
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(shield)
        }
    }
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.covered = visible; view.apply() }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.shield.removeFromSuperview() }
}

@MainActor final class OfflineStore: ObservableObject {
    @Published private(set) var title = ""
    @Published private(set) var fraction = 0.0
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    private var job: Task<Void, Never>?
    private let library: Library
    init(_ library: Library) { self.library = library }

    var cancellable: Bool { job != nil }
    func cancel() { job?.cancel() }

    struct Job: Identifiable {
        let id = UUID()
        let title: String
        let load: @MainActor () async throws -> NetworkStream
    }
    @Published var waiting: [Job] = []
    @Published private(set) var failed: [Job] = []
    @Published var paused = false { didSet { if !paused { advance() } } }

    func saveFolder(_ entries: [NetworkEntry], server: NetworkConnection) {
        waiting += entries.filter { !$0.folder && NetworkBrowser.isVideo($0.url) }.map { entry in
            Job(title: entry.name) { try await server.open(entry.url) }
        }
        advance()
    }

    func retry() {
        waiting += failed
        failed.removeAll()
        advance()
    }

    func clear() { waiting.removeAll(); failed.removeAll() }

    private func advance() {
        guard !busy, !paused, !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        title = next.title
        fraction = 0
        busy = true
        message = ""
        job = Task {
            defer { job = nil; busy = false; advance() }
            do {
                let stream = try await next.load()
                defer { stream.cancel() }
                let file = try await Self.stage(stream) { self.fraction = $0 }
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                try library.adopt(file, title: next.title)
                message = "Saved to On device"
            } catch {
                if Task.isCancelled { message = "Download cancelled" }
                else {
                    failed.append(next)
                    message = "Save failed. Retry in Performance & storage."
                    if (error as? CocoaError)?.code == .fileWriteOutOfSpace { paused = true }
                }
            }
        }
    }

    func copy(_ url: URL) async {
        guard !busy, !library.importing else { return }
        busy = true
        title = url.lastPathComponent
        message = ""
        fraction = 0
        defer { busy = false; advance() }
        let before = Set(library.movies.map(\.id))
        await library.add(url)
        message = library.movies.contains { !before.contains($0.id) } ? "Saved to On device" : "Copy failed"
    }

    func start(_ original: NetworkStream) {
        waiting.append(Job(title: original.title) { original.previewStream() })
        advance()
    }

    nonisolated static func stage(_ stream: NetworkStream, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        let ext = stream.source.pathExtension.lowercased()
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension(ext)
        guard stream.length > 0, !ext.isEmpty, ext.count < 16, ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              FileManager.default.createFile(atPath: url.path, contents: nil,
                 attributes: [.protectionKey: FileProtectionType.complete]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var offset: Int64 = 0
            while offset < stream.length {
                try Task.checkCancellation()
                let end = offset + min(262144, stream.length - offset)
                let bytes = try await stream.read(offset..<end)
                guard bytes.count == Int(end - offset) else { throw NetworkProblem.changed }
                try handle.write(contentsOf: bytes)
                offset = end
                if offset == stream.length || offset % 2097152 == 0 {
                    await progress(Double(offset) / Double(stream.length))
                }
            }
            try handle.synchronize()
            return url
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }
}

struct DownloadQueue: View {
    @EnvironmentObject private var store: OfflineStore
    var body: some View {
        if store.busy {
            ProgressView(store.title, value: store.fraction)
            if store.cancellable { Button("Cancel current download") { store.cancel() } }
        }
        if !store.message.isEmpty { Text(store.message).font(.caption) }
        if store.waiting.isEmpty && !store.busy && store.failed.isEmpty { Text("No downloads queued") }
        if !store.waiting.isEmpty || store.paused || store.busy {
            Toggle("Pause after current file", isOn: $store.paused)
            ForEach(store.waiting) { item in
                HStack {
                    Text(item.title).lineLimit(1)
                    Spacer()
                    Button("Move up", systemImage: "arrow.up.to.line") {
                        guard let index = store.waiting.firstIndex(where: { $0.id == item.id }) else { return }
                        let moved = store.waiting.remove(at: index)
                        store.waiting.insert(moved, at: 0)
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    Button("Remove", systemImage: "xmark") { store.waiting.removeAll { $0.id == item.id } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
        }
        if !store.failed.isEmpty { Button("Retry \(store.failed.count) failed downloads") { store.retry() } }
        if !store.waiting.isEmpty || !store.failed.isEmpty {
            Button("Clear waiting and failed downloads", role: .destructive) { store.clear() }
            Text("The queue lasts until you quit Sceneo. Keep connected sources available.").font(.caption)
        }
    }
}

struct OfflineAction: View {
    @EnvironmentObject private var downloads: OfflineStore
    let stream: NetworkStream
    var body: some View {
        VStack(spacing: 6) {
            if downloads.busy {
                Text(downloads.title).lineLimit(1)
                ProgressView(value: downloads.fraction)
                if downloads.cancellable { Button("Cancel download", role: .destructive) { downloads.cancel() } }
                Button("Add to download queue") { downloads.start(stream) }
            } else {
                Button("Save offline · " + ByteCountFormatter.string(fromByteCount: stream.length, countStyle: .file),
                       systemImage: "arrow.down.circle") { downloads.start(stream) }
                if downloads.title == stream.title { Text(downloads.message).font(.caption) }
            }
        }
    }
}

private struct VisibilitySettings: View {
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var cloud: CloudStore
    var body: some View {
        Form {
            Section {
                ForEach(shares.allLocations) { item in
                    Toggle(item.title, isOn: Binding(get: { item.hidden != true }, set: { shares.setHidden(!$0, id: item.id) }))
                }
                ForEach(cloud.allLocations) { item in
                    Toggle(item.title, isOn: Binding(get: { item.hidden != true }, set: { cloud.setHidden(!$0, id: item.id) }))
                }
            } header: { Text("Visible locations") } footer: {
                Text("Hidden sources stay saved and are excluded from browsing, search and automatic scans. Local copies remain visible. Use device unlock to restrict access to Sceneo.")
            }
        }.navigationTitle("Library visibility")
    }
}

struct PrivacySettings: View {
    @EnvironmentObject private var privacy: PrivacyState
    @EnvironmentObject private var downloads: OfflineStore
    @AppStorage("privatePlayback") private var incognito = false
    var body: some View {
        Section {
            Toggle("Require device unlock", isOn: Binding(get: { privacy.enabled }, set: { value in
                Task { await privacy.verify(setting: value) }
            })).disabled(privacy.checking)
            if !privacy.message.isEmpty { Text(privacy.message).font(.caption) }
            Toggle("Private playback", isOn: $incognito)
            NavigationLink("Library visibility") { VisibilitySettings() }
        } header: { Text("Privacy") } footer: {
            Text("Device lock hides Sceneo in the app switcher and locks it in the background. Private playback skips new history, progress and automatic watched marks. Existing records and thumbnails remain.")
        }
        if downloads.busy || !downloads.message.isEmpty {
            Section("Offline copies") {
                Text(downloads.title)
                if downloads.busy {
                    ProgressView(value: downloads.fraction)
                    if downloads.cancellable { Button("Cancel download", role: .destructive) { downloads.cancel() } }
                } else { Text(downloads.message) }
            }
        }
    }
}

struct CloudCopy: View {
    @EnvironmentObject private var downloads: OfflineStore
    let url: URL
    var body: some View {
        Button("Keep a local copy", systemImage: "arrow.down.circle") {
            Task { await downloads.copy(url) }
        }.disabled(downloads.busy)
        if downloads.title == url.lastPathComponent { Text(downloads.message).font(.caption) }
    }
}

@MainActor final class VisualIndex: ObservableObject {
    static let shared = VisualIndex()
    private(set) var revision = 0
    @Published private(set) var words = [String: String]() { didSet { revision &+= 1 } }
    @Published private(set) var scanning = false
    @Published var status = ""
    private let file = SharedFolder.base.appending(path: "visual-labels.json")
    private var task: Task<Void, Never>?

    init() {
        if let data = try? Data(contentsOf: file) { words = (try? JSONDecoder().decode([String:String].self, from: data)) ?? [:] }
    }

    nonisolated static func classify(_ image: CGImage) throws -> String {
        let request = VNClassifyImageRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).filter { $0.confidence >= 0.35 }.prefix(8)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }.joined(separator: " ")
    }

    func scan(_ library: Library) {
        guard !scanning else { return }
        scanning = true
        let movies = library.movies
        task = Task {
            defer { scanning = false; task = nil }
            var next = [String: String]()
            for (i, movie) in movies.enumerated() {
                if Task.isCancelled { status = "Scan cancelled"; return }
                status = "Analyzing \(i + 1) of \(movies.count)"
                if let labels = words[movie.id] { next[movie.id] = labels; continue }
                if let frame = await Stills.shared.frame(library.url(movie), bulk: true) {
                    next[movie.id] = await Task.detached(priority: .utility) { try? Self.classify(frame) }.value
                }
            }
            guard !Task.isCancelled else { status = "Scan cancelled"; return }
            do {
                try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
                words = next
                status = "\(next.values.filter { !$0.isEmpty }.count) videos labeled"
            } catch { status = "Could not save visual labels" }
        }
    }

    func stop() { task?.cancel() }

    func clear() {
        do {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            words = [:]
            status = ""
        } catch { status = "Could not clear labels" }
    }
}

// A transfer carries organization and progress only. UUIDs and paths differ across installations.
struct Transfer: Codable, FileDocument {
    struct Mark: Codable, Equatable { let time: Double; let name: String }
    struct Record: Codable, Equatable {
        let key: String
        let position: Double
        let favorite: Bool
        let watched: Bool
        let queued: Bool
        let collection: String
        let tags: String
        var marks: [Mark]
    }
    static var readableContentTypes: [UTType] { [.json] }
    var version = 1
    var records: [Record] = []
    init() {}
    init(configuration: ReadConfiguration) throws {
        self = try JSONDecoder().decode(Self.self, from: configuration.file.regularFileContents ?? Data())
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try JSONEncoder().encode(self))
    }

    static func fingerprint(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let part = try handle.read(upToCount: 1048576), !part.isEmpty else { break }
            hash.update(data: part)
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    static func read(_ url: URL) throws -> Transfer {
        let grant = url.startAccessingSecurityScopedResource()
        defer { if grant { url.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let limit = 16 * 1024 * 1024
        let data = try input.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        let doc = try JSONDecoder().decode(Transfer.self, from: data)
        guard doc.valid else { throw CocoaError(.fileReadCorruptFile) }
        return doc
    }

    var valid: Bool {
        version == 1 && records.count <= 100000 && records.allSatisfy { row in
            row.position.isFinite && row.position >= 0 && row.position < 31536000 &&
            row.marks.allSatisfy { $0.time.isFinite && $0.time >= 0 && $0.time < 31536000 }
        }
    }

    @MainActor static func keys(_ library: Library) async throws -> [String: String] {
        let urls = library.movies.map { ($0.id, library.url($0)) }
        let worker = Task.detached(priority: .utility) {
            // Imported copies have immutable contents and unique IDs.
            let file = SharedFolder.base.appending(path: "sync-fingerprints.json")
            let cache = (try? JSONDecoder().decode([String:String].self, from: Data(contentsOf: file))) ?? [:]
            var keys = [String: String]()
            for (id, url) in urls {
                try Task.checkCancellation()
                keys[id] = try cache[id] ?? fingerprint(url)
            }
            if keys != cache { try JSONEncoder().encode(keys).write(to: file, options: [.atomic, .completeFileProtection]) }
            return keys
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    @MainActor static func make(_ library: Library, keys: [String:String]) throws -> Transfer {
        guard let db = library.catalog else { throw Catalog.Failure.database }
        var transfer = Transfer()
        for movie in library.movies {
            guard let key = keys[movie.id] else { continue }
            let marks = try db.bookmarks(movie.id).map { Mark(time: $0.seconds, name: $0.title) }
            transfer.records.append(Record(key: key, position: movie.position, favorite: movie.favorite,
                watched: movie.watched, queued: movie.queued, collection: movie.collection, tags: movie.tags, marks: marks))
        }
        return transfer
    }

    @MainActor func apply(_ library: Library, keys: [String:String]) throws -> Int {
        guard let db = library.catalog else { throw Catalog.Failure.database }
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var count = 0
        try db.transaction {
            for movie in library.movies {
                guard let key = keys[movie.id], let record = byKey[key] else { continue }
                let id = movie.id
                if movie.favorite != record.favorite { try db.toggle(id) }
                if movie.queued != record.queued { try db.queue(id) }
                try db.watched(record.watched, id: id)
                try db.save(record.position, id: id, session: .playback)
                try db.organize(id, collection: record.collection, tags: record.tags)
                var seen = Set(try db.bookmarks(id).map { String($0.seconds) + "|" + $0.title })
                for mark in record.marks where seen.insert(String(mark.time) + "|" + mark.name).inserted {
                    try db.bookmark(id, at: mark.time, title: mark.name)
                }
                count += 1
            }
        }
        library.movies = try db.list()
        for movie in library.movies {
            if let key = keys[movie.id], byKey[key] != nil, let duration = library.lastRuntime(movie.id) {
                WatchHistory.shared.checkpoint(movie.id, share: nil, time: movie.position, duration: duration)
            }
        }
        return count
    }
}


// Use a dedicated file in a user-selected folder. Only the app's own file is coordinated.
struct SyncState: Codable {
    var link: CloudLink
    var baseline = [String: String]()
    static var url: URL { SharedFolder.base.appending(path: "device-sync.json") }

    static func load() -> SyncState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    struct Envelope: Codable {
        let format: String
        let payload: Transfer
    }

    static func signature(_ record: Transfer.Record) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(record)).prefix(32)).base64EncodedString()
    }

    static func merge(_ local: Transfer, _ remote: Transfer, since baseline: [String:String]) throws -> Transfer {
        var next = Dictionary(remote.records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for item in local.records {
            guard let other = next[item.key] else { next[item.key] = item; continue }
            let changed = try baseline[item.key].map { try signature(item) != $0 } ?? false
            var merged = changed ? item : other
            var seen = Set(merged.marks.map { String($0.time) + "|" + $0.name })
            for mark in (changed ? other : item).marks where seen.insert(String(mark.time) + "|" + mark.name).inserted {
                merged.marks.append(mark)
            }
            merged.marks.sort { $0.time == $1.time ? $0.name < $1.name : $0.time < $1.time }
            next[item.key] = merged
        }
        var result = Transfer()
        result.records = next.values.sorted { $0.key < $1.key }
        return result
    }

    func exchange(_ local: Transfer) throws -> (Transfer, CloudLink) {
        let (grant, renewed) = try CloudAccess.restore(link)
        defer { withExtendedLifetime(grant) {} }
        let path = grant.root.appending(path: "Sceneo-sync-v1.json")
        let coordinator = NSFileCoordinator()
        var problem: NSError?
        var result: Result<Transfer, Error>?
        coordinator.coordinate(writingItemAt: path, options: [], error: &problem) { file in
            result = Result {
                let manager = FileManager.default
                let format = "sceneo.sync.v1"
                var remote = Transfer()
                if manager.fileExists(atPath: file.path) {
                    let info = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
                    guard info.isSymbolicLink != true, let bytes = info.fileSize, bytes <= 16777216 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: file))
                    guard envelope.format == format, envelope.payload.valid else { throw CocoaError(.fileReadCorruptFile) }
                    remote = envelope.payload
                }
                let merged = try Self.merge(local, remote, since: baseline)
                let data = try JSONEncoder().encode(Envelope(format: format, payload: merged))
                guard merged.valid, data.count <= 16777216 else { throw CocoaError(.fileWriteOutOfSpace) }
                try Task.checkCancellation()
                try data.write(to: file, options: .atomic)
                return merged
            }
        }
        if let problem { throw problem }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return (try result.get(), renewed ?? link)
    }
}

@MainActor final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()
    static let identifier = "local.sceneo.library-sync"
    @Published var sync = SyncState.load()
    @Published var message = ""
    @Published private(set) var busy = false
    @Published private(set) var automatic = UserDefaults.standard.bool(forKey: "automaticSync")

    func register(_ library: Library) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { task in
            let work = Task { @MainActor in
                self.schedule()
                let done = await self.run(library, scheduled: true)
                task.setTaskCompleted(success: done)
            }
            task.expirationHandler = { work.cancel() }
        }
        schedule()
    }

    func enable(_ value: Bool) {
        automatic = value
        UserDefaults.standard.set(value, forKey: "automaticSync")
        schedule()
    }

    func schedule() {
        let scheduler = BGTaskScheduler.shared
        scheduler.cancel(taskRequestWithIdentifier: Self.identifier)
        guard automatic else { return }
        let request = BGProcessingTaskRequest(identifier: Self.identifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 1800)
        do { try scheduler.submit(request) }
        catch { message = "iOS background scheduling unavailable. Foreground refresh remains enabled." }
    }

    @discardableResult
    func run(_ library: Library, scheduled: Bool = false) async -> Bool {
        guard !busy, !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable else { return false }
        if scheduled {
            guard automatic, !FullPlayback.isBusy, !library.importing,
                  !UserDefaults.standard.bool(forKey: "privatePlayback") else { return false }
            if sync == nil { sync = SyncState.load() }
        }
        guard let sync, !scheduled || sync.link.id == SyncState.load()?.link.id else { return false }
        busy = true
        defer { busy = false }
        do {
            let keys = try await Transfer.keys(library)
            try Task.checkCancellation()
            let local = try Transfer.make(library, keys: keys)
            let operation = Task.detached(priority: .utility) { try sync.exchange(local) }
            let (merged, link) = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: { operation.cancel() }
            try Task.checkCancellation()
            guard try Transfer.make(library, keys: keys).records == local.records else {
                message = "Local edits detected during sync. Sync again before using another device."
                return false
            }
            let count = try merged.apply(library, keys: keys)
            let snapshot = try Transfer.make(library, keys: keys)
            var next = SyncState(link: link)
            for record in snapshot.records { next.baseline[record.key] = try SyncState.signature(record) }
            try JSONEncoder().encode(next).write(to: SyncState.url, options: [.atomic, .completeFileProtection])
            self.sync = next
            message = "Synced \(count) local videos · " + Date().formatted(date: .abbreviated, time: .shortened)
            return true
        } catch {
            message = "Sync incomplete. Check folder access, storage and the shared file."
            return false
        }
    }
}

struct SyncPanel: View {
    @EnvironmentObject private var library: Library
    @ObservedObject private var engine = SyncEngine.shared
    @State private var picker = false


    @State private var confirm = false

    var body: some View {
        Section("Shared folder sync") {
            Text("Choose the same private cloud folder on both devices. Sync Now exchanges progress, lists, tags and bookmarks for identical local files. Anyone with folder access can read or change this data.")
            if let sync = engine.sync {
                Text(sync.link.title).font(.headline)
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { confirm = true }
                    .disabled(engine.busy)
                if SyncState.load()?.link.id == sync.link.id {
                    Toggle("Automatic sync", isOn: Binding(get: { engine.automatic }, set: { engine.enable($0) }))
                        .disabled(engine.busy)
                    Text("Refreshes on opening Sceneo and when iOS schedules background work. Locked devices or offline providers may defer sync.").font(.caption)
                }
                Button("Disconnect folder", role: .destructive) {
                    do {
                        if FileManager.default.fileExists(atPath: SyncState.url.path) {
                            try FileManager.default.removeItem(at: SyncState.url)
                        }
                        engine.enable(false)
                        engine.sync = nil
                        engine.message = "The shared file remains in the folder."
                    } catch { engine.message = "Unable to disconnect" }
                }.disabled(engine.busy)
            } else { Button("Choose sync folder") { picker = true } }
            if engine.busy { ProgressView("Comparing videos…") }
            if !engine.message.isEmpty { Text(engine.message).font(.footnote) }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.folder]) { result in
            do {
                let access = try CloudAccess(result.get())
                engine.sync = SyncState(link: try access.link(provider: .other, folder: true))
                engine.message = ""
            } catch { engine.message = "Choose a folder that supports read and write access." }
        }
        .confirmationDialog("Sync with Sceneo-sync-v1.json?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Sync now") { Task { await engine.run(library) } }
        } message: {
            Text("First sync uses shared values for matching videos. Later, local changes take priority over conflicts. Bookmarks are combined. Sync one device at a time and let Files finish uploading.")
        }
    }

}

struct DeviceTools: View {
    @EnvironmentObject private var library: Library
    @ObservedObject private var vision = VisualIndex.shared
    @State private var transfer = Transfer()
    @State private var exporting = false
    @State private var importing = false
    @State private var confirm = false
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        Form {
            Section("Visual search") {
                Text("Analyze a still from each on-device video using Apple Vision. Search for suggested English labels like beach or dog. Frames stay on this device and labels can be inaccurate.")
                if vision.scanning { Button("Stop scan") { vision.stop() } }
                else {
                    Button("Analyze on-device videos") { vision.scan(library) }
                    Button("Clear visual labels", role: .destructive) { vision.clear() }
                }
                if !vision.status.isEmpty { Text(vision.status) }
            }
            SyncPanel()
            Section("Transfer between devices") {
                Text("Export to a private Files location, then import on your other device. The JSON includes labels, bookmark names, favorites and progress for local copies. Videos and account details are excluded. Comparing files reads each video in full.")
                Button("Export library data") { perform(nil) }.disabled(busy)
                Button("Import library data") { importing = true }.disabled(busy)
                if busy { ProgressView("Matching videos…") }
                if !status.isEmpty { Text(status) }
            }
        }.navigationTitle("Device tools")
        .fileExporter(isPresented: $exporting, document: transfer, contentType: .json, defaultFilename: "Sceneo-library") {
            switch $0 {
            case .success: status = "Library data exported"
            case .failure: status = "Export failed"
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                Task {
                    do {
                        transfer = try await Task.detached { try Transfer.read(url) }.value
                        confirm = true
                    } catch { status = "Unable to read Sceneo data" }
                }
            } catch { status = "Unable to open file" }
        }
        .confirmationDialog("Replace progress, favorites, watchlist, collections and tags for matching videos? Bookmarks will be merged.", isPresented: $confirm, titleVisibility: .visible) {
            Button("Import matching records") { perform(transfer) }
        }
    }

    private func perform(_ incoming: Transfer?) {
        busy = true
        status = ""
        Task {
            defer { busy = false }
            do {
                let keys = try await Transfer.keys(library)
                if let incoming { status = "\(try incoming.apply(library, keys: keys)) matching videos updated" }
                else { transfer = try Transfer.make(library, keys: keys); exporting = true }
            } catch { status = "Could not transfer library data" }
        }
    }
}
