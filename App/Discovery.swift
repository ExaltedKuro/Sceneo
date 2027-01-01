import SwiftUI
import CryptoKit
import BackgroundTasks

struct IndexedPath: Codable, Identifiable, Equatable {
    let source: UUID
    let parts: [String]
    let folder: Bool
    let revision: String
    var discovered = Date()
    var id: String { source.uuidString + "/" + parts.joined(separator: "/") }
    var title: String { parts.last ?? "" }

    func url(in root: URL) throws -> URL {
        guard parts.allSatisfy({ !$0.isEmpty && ![".", ".."].contains($0) && !$0.contains("/") }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var url = root
        for (i, part) in parts.enumerated() {
            url.appendPathComponent(part, isDirectory: folder || i < parts.count - 1)
        }
        return url
    }

    var artwork: URL {
        SharedFolder.base.appending(path: "Artwork/cloud-" + source.uuidString)
            .appending(path: SHA256.hash(data: Data((id + revision).utf8)).map { String(format: "%02x", $0) }.joined() + ".jpg")
    }
}

actor IndexDisk {
    static let shared = IndexDisk()
    private func file(_ id: UUID) -> URL { SharedFolder.base.appending(path: id.uuidString + ".index") }
    func load(_ id: UUID) -> [IndexedPath] {
        guard let data = try? Data(contentsOf: file(id)),
              let rows = try? JSONDecoder().decode([IndexedPath].self, from: data) else { return [] }
        return rows.filter { $0.source == id }
    }
    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
        try? FileManager.default.removeItem(at: SharedFolder.base.appending(path: "Artwork/cloud-" + id.uuidString))
    }
    func commit(_ rows: [IndexedPath], id: UUID) throws -> [IndexedPath] {
        let old = Dictionary(load(id).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        var next = rows.filter { seen.insert($0.id).inserted }
        for i in next.indices {
            if let prior = old[next[i].id], prior.revision == next[i].revision { next[i].discovered = prior.discovered }
        }
        try Task.checkCancellation()
        try JSONEncoder().encode(next).write(to: file(id), options: [.atomic, .completeFileProtection])
        return next
    }
}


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

private enum PreviewRevision: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var previewRevision: Int {
        get { self[PreviewRevision.self] }
        set { self[PreviewRevision.self] = newValue }
    }
}

extension DriveEntry {
    func poster(_ session: UUID) -> IndexedPath {
        IndexedPath(source: session, parts: [id], folder: false, revision: "|\(bytes)")
    }
}

struct PreviewBatchButton: View {
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var library: Library
    var extraServer: NetworkConnection? = nil
    var drive: (any AccountDrive)? = nil
    var session: UUID? = nil
    var temporaryFiles: CloudAccess? = nil

    var body: some View {
        HStack(spacing: 10) {
            if index.preparing {
                ProgressView().controlSize(.small)
                Text(index.status).lineLimit(2)
                Spacer(minLength: 2)
                Button("Stop") { index.cancel() }
            } else {
                Button {
                    if index.running { index.cancel() }
                    index.scan(shares, local: library.movies.map { library.url($0) }, artwork: true,
                               extraServer: extraServer, drive: drive, session: session, temporaryFiles: temporaryFiles,
                               userInitiated: true)
                } label: {
                    Label("Prepare all previews", systemImage: "photo.stack.fill")
                        .font(.subheadline.bold()).foregroundStyle(Cinema.lilac).frame(minHeight: 40)
                }.buttonStyle(.plain)
                Spacer(minLength: 2)
                if index.showPreviewResult { Text(index.status).lineLimit(3).multilineTextAlignment(.trailing) }
            }
        }.font(.caption).foregroundStyle(Cinema.silver)
            .padding(.horizontal, 14).frame(minHeight: 42)
            .background(Cinema.panel, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16).padding(.vertical, 4)
    }
}

// A manual scan can request extended processing on iOS 26. Automatic refreshes
// only use the finite UIKit allowance. Neither mechanism keeps the app alive indefinitely.
@MainActor final class PreviewExecution {
    private var allowance: UIBackgroundTaskIdentifier = .invalid
    private var requestID: String?
    private var continued: BGTask?
    private var completed = 0

    func start(manual: Bool, expire: @escaping @MainActor () -> Void,
               stop: @escaping @MainActor () -> Void) {
        allowance = UIApplication.shared.beginBackgroundTask(withName: "Sceneo previews") {
            Task { @MainActor in
                if self.allowance != .invalid { expire() }
            }
        }
        guard manual, #available(iOS 26.0, *), let bundle = Bundle.main.bundleIdentifier else { return }
        let id = bundle + ".previews." + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            Task { @MainActor in
                guard let self, self.requestID == id, let work = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.continued = work
                work.expirationHandler = {
                    Task { @MainActor in
                        if self.requestID == id { stop() }
                    }
                }
                self.report(self.completed)
                self.endAllowance()
            }
        }) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Preparing previews",
                                                       subtitle: "Checking libraries")
        request.strategy = .fail
        requestID = id
        do { try scheduler.submit(request) } catch { requestID = nil }
    }

    func report(_ count: Int) {
        completed = count
        if #available(iOS 26.0, *), let work = continued as? BGContinuedProcessingTask {
            // Recursive walks have no final total until the last folder.
            work.progress.totalUnitCount = Int64(count + 1)
            work.progress.completedUnitCount = Int64(count)
            work.updateTitle("Preparing previews", subtitle: "\(count) videos checked")
        }
    }

    private func endAllowance() {
        if allowance != .invalid {
            UIApplication.shared.endBackgroundTask(allowance)
            allowance = .invalid
        }
    }

    func finish(success: Bool) {
        if let requestID, continued == nil {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: requestID)
        }
        requestID = nil
        if #available(iOS 26.0, *), let work = continued as? BGContinuedProcessingTask, success {
            work.progress.completedUnitCount = work.progress.totalUnitCount
        }
        continued?.expirationHandler = nil
        continued?.setTaskCompleted(success: success)
        continued = nil
        endAllowance()
    }
}

@MainActor final class MediaIndex: ObservableObject {
    @Published private(set) var previewRevision = 0
    @Published private(set) var showPreviewResult = false
    private var directSession: UUID?

    func closeDrive(_ id: UUID) {
        let pending = directSession == id ? job : nil
        if directSession == id { cancel() }
        Task {
            await pending?.value
            await IndexDisk.shared.remove(id)
        }
    }

    private var execution: PreviewExecution?
    private var resumeScan: (() -> Void)?
    private var pendingSMB = Set<UUID>()
    private var configuredIDs: Set<UUID>?
    private(set) var lastCounts = Stills.Counts()

    func foreground(_ shares: SharedFolders, refresh: Bool) {
        if let resumeScan {
            self.resumeScan = nil
            resumeScan()
        } else if refresh && !running {
            refreshSMB(shares, ids: Set(shares.items.filter { $0.kind == .smb }.map(\.id)))
        }
    }

    func refreshSMB(_ shares: SharedFolders, ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if running || resumeScan != nil { pendingSMB.formUnion(ids); return }
        scan(shares, automaticSMB: true, only: ids)
    }

    static func filePreview(_ row: IndexedPath, access: CloudAccess) async -> Stills.Counts {
        if await Stills.shared.savedPoster(row) { return .init(cached: 1) }
        guard let url = try? row.url(in: access.root), !Task.isCancelled,
              await Task.detached(priority: .utility, operation: { access.resident(url) }).value else { return .init(missing: 1) }
        defer { withExtendedLifetime(access) {} }
        return await Stills.shared.frame(url, cloud: row, bulk: true) != nil ? .init(generated: 1) : .init(failed: 1)
    }

    private func prepareDrive(_ drive: any AccountDrive, id: UUID, token: UUID) async -> (Stills.Counts, Int) {
        var pending: [String?] = [nil]
        var seen = Set<String>()
        var counts = Stills.Counts(), failed = 0
        while !pending.isEmpty && !Task.isCancelled {
            let parent = pending.removeLast()
            do {
                while FullPlayback.isBusy { try await Task.sleep(for: .milliseconds(400)) }
                let entries = try await drive.list(parent)
                for file in entries where seen.insert(file.id).inserted {
                    try Task.checkCancellation()
                    if file.folder { pending.append(file.id); continue }
                    guard file.bytes > 0, NetworkBrowser.isVideo(file.url) else { continue }
                    let row = file.poster(id)
                    if await Stills.shared.savedPoster(row) { counts.cached += 1; continue }
                    guard PreviewNetwork.shared.permitted else { counts.missing += 1; continue }
                    let stream = NetworkStream(url: file.url, length: file.bytes, revision: nil) { range in
                        try await drive.read(file, range)
                    }
                    if await Stills.shared.frame(file.url, stream: stream, cloud: row, bulk: true) != nil { counts.generated += 1 }
                    else { counts.failed += 1 }
                    guard generation == token else { break }
                    status = counts.summary
                    execution?.report(counts.total)
                    if counts.total.isMultiple(of: 12) { previewRevision += 1 }
                }
            } catch { failed += 1 }
        }
        return (counts, failed)
    }


    @Published private(set) var hits = [LibraryHit]()
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var unavailable = [SharedFolder]()
    @Published private(set) var preparing = false
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private var indexed = Set<UUID>()
    private var roots = [UUID: URL]()
    var completeRows: [(URL?, UUID, [IndexedPath])] {
        indexed.compactMap { id in
            guard let list = rows[id], roots[id] != nil || cloud.contains(where: { $0.id == id }) else { return nil }
            return (roots[id], id, list)
        }
    }
    private var sessions = [UUID: WeakSession]()

    private(set) var revision = 0
    @Published private(set) var rows = [UUID: [IndexedPath]]() { didSet { revision &+= 1 } }
    @Published private(set) var cloudFailures = [String]()
    private var cloud: [CloudLink] = []
    private var retained = [UUID: NetworkConnection]()
    func server(_ id: UUID) -> NetworkConnection? { sessions[id]?.server ?? retained[id] }

    func reusableServer(for folder: SharedFolder) -> NetworkConnection? {
        guard folder.remembered || !folder.needsLogin,
              let server = server(folder.id), server.root == folder.root else { return nil }
        return server
    }

    private func retain(_ server: NetworkConnection, for folder: SharedFolder) {
        guard folder.remembered || !folder.needsLogin else {
            retained[folder.id] = nil
            return
        }
        if retained[folder.id] == nil, retained.count >= 3, let old = retained.keys.first {
            retained[old] = nil
        }
        retained[folder.id] = server
    }
    @Published private(set) var imports = [String: Date]() { didSet { revision &+= 1 } }
    func trackImports(_ ids: [String]) async {
        let local = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        let paths = ids.map { IndexedPath(source: local, parts: [$0], folder: false, revision: "", discovered: .distantPast) }
        var next = paths
        let old = await IndexDisk.shared.load(local)
        if !old.isEmpty || ids.count == 1 {
            let now = Date()
            for i in next.indices { next[i].discovered = now }
        }
        guard !Task.isCancelled, let saved = try? await IndexDisk.shared.commit(next, id: local), !Task.isCancelled else { return }
        imports = Dictionary(uniqueKeysWithValues: saved.map { ($0.title, $0.discovered) })
    }

    func configure(_ shares: SharedFolders, links: [CloudLink], automatic: Bool, previews: Bool = false) async {
        let ids = Set(shares.items.map(\.id) + links.map(\.id))
        if configuredIDs == ids && (running || resumeScan != nil) { return }
        cancel()
        cloudFailures = []
        unavailable = []
        cloud = links
        for id in rows.keys.filter({ !ids.contains($0) }) { remove(id) }
        for id in ids where rows[id] == nil {
            let cached = await IndexDisk.shared.load(id)
            guard !Task.isCancelled else { return }
            rows[id] = cached
        }
        hits = shares.items.flatMap { folder in
            (rows[folder.id] ?? []).compactMap { row -> LibraryHit? in
                guard let url = try? row.url(in: folder.root) else { return nil }
                return LibraryHit(share: folder, entry: NetworkEntry(url: url, folder: row.folder, revision: row.revision))
            }
        }
        status = ""
        configuredIDs = ids
        if automatic { scan(shares, refresh: true, automaticSMB: previews) }
    }

    static func cloudRows(_ link: CloudLink) async throws -> [IndexedPath] {
        let (grant, _) = try await Task.detached { try CloudAccess.restore(link) }.value
        return try await fileRows(grant, id: link.id, folder: link.folder)
    }

    private static func fileRows(_ grant: CloudAccess, id: UUID, folder: Bool) async throws -> [IndexedPath] {
        if !folder {
            return NetworkBrowser.isVideo(grant.root) ? [IndexedPath(source: id, parts: [], folder: false, revision: "")] : []
        }
        var result = [IndexedPath]()
        var pending: [(URL, [String])] = [(grant.root, [])]
        while let (url, parts) = pending.popLast() {
            while FullPlayback.isBusy { try await Task.sleep(for: .milliseconds(400)) }
            try Task.checkCancellation()
            guard parts.count < 128 else { throw CocoaError(.fileReadUnknown) }
            let entries = try await Task.detached(priority: .utility) { try grant.list(url) }.value
            for entry in entries where entry.folder || NetworkBrowser.isVideo(entry.url) {
                let path = parts + [entry.name]
                result.append(IndexedPath(source: id, parts: path, folder: entry.folder, revision: entry.revision))
                if entry.folder { pending.append((entry.url, path)) }
            }
        }
        return result
    }

    private final class WeakSession {
        weak var server: NetworkConnection?
        init(_ server: NetworkConnection) { self.server = server }
    }

    func opened(_ folder: SharedFolder, server: NetworkConnection) {
        sessions[folder.id] = WeakSession(server)
        retain(server, for: folder)
        indexed.remove(folder.id)
        unavailable.removeAll { $0.id == folder.id }
    }

    func cancel() {
        resumeScan = nil
        pendingSMB.removeAll()
        execution?.finish(success: false)
        execution = nil
        generation = UUID()
        job?.cancel()
        job = nil
        running = false
        if preparing { previewRevision += 1 }
        preparing = false
        directSession = nil
        showPreviewResult = false
        status = "Stopped"
    }

    func remove(_ id: UUID) {
        if running || resumeScan != nil { cancel() }
        retained[id] = nil
        rows[id] = nil
        Task { await IndexDisk.shared.remove(id) }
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

    func scan(_ shares: SharedFolders, local: [URL] = [], artwork: Bool = false, refresh: Bool = false,
              extraServer: NetworkConnection? = nil, drive: (any AccountDrive)? = nil, session: UUID? = nil,
              temporaryFiles: CloudAccess? = nil, automaticSMB: Bool = false, only: Set<UUID>? = nil,
              userInitiated: Bool = false) {
        guard !running else { return }
        let targets = shares.items.filter { only?.contains($0.id) ?? (refresh || artwork || !indexed.contains($0.id)) }
        let locations = only == nil ? cloud.filter { refresh || artwork || !indexed.contains($0.id) } : []
        guard !targets.isEmpty || !locations.isEmpty || artwork else { return }
        resumeScan = nil
        running = true
        preparing = artwork
        directSession = session
        showPreviewResult = false
        status = artwork ? "Preparing thumbnails…" : "Searching folders…"
        if let only { unavailable.removeAll { only.contains($0.id) } }
        else { unavailable = []; cloudFailures = [] }
        let token = UUID()
        generation = token
        if artwork || automaticSMB && targets.contains(where: { $0.kind == .smb }) {
            let lease = PreviewExecution()
            execution = lease
            lease.start(manual: artwork && userInitiated, expire: { [weak self] in
                guard let self, self.generation == token else { return }
                let queued = self.pendingSMB
                self.cancel()
                self.pendingSMB = queued
                self.status = "Paused until Sceneo reopens"
                self.resumeScan = { [weak self] in
                    self?.scan(shares, local: local, artwork: artwork, refresh: refresh,
                               extraServer: extraServer, drive: drive, session: session, temporaryFiles: temporaryFiles,
                               automaticSMB: automaticSMB, only: only)
                }
            }, stop: { [weak self] in
                if self?.generation == token { self?.cancel() }
            })
        }
        job = Task(priority: .utility) {
            var counts = Stills.Counts()
            var batches = [(NetworkConnection, [NetworkEntry])]()
            @MainActor func prepare(_ entries: [NetworkEntry], _ server: NetworkConnection?) async {
                let before = counts
                let result = await Stills.shared.prepare(entries, using: server) { partial in
                    guard self.generation == token else { return }
                    var current = before
                    current.add(partial)
                    self.execution?.report(current.total)
                    if artwork { self.status = current.summary }
                }
                guard self.generation == token else { return }
                counts.add(result)
                self.execution?.report(counts.total)
                if artwork { self.status = counts.summary }
            }
            var failures = 0
            if artwork {
                await prepare(local.map { NetworkEntry(url: $0, folder: false) }, nil)
            }
            if artwork, let drive, let session {
                let result = await prepareDrive(drive, id: session, token: token)
                guard generation == token else { return }
                counts.add(result.0)
                failures += result.1
            }
            if artwork, let temporaryFiles, let session {
                do {
                    let paths = try await Self.fileRows(temporaryFiles, id: session, folder: true)
                    for row in paths where !row.folder {
                        try Task.checkCancellation()
                        counts.add(await Self.filePreview(row, access: temporaryFiles))
                        guard generation == token else { return }
                        if counts.total.isMultiple(of: 12) {
                            previewRevision += 1
                            status = counts.summary
                            execution?.report(counts.total)
                        }
                    }
                } catch { failures += 1 }
            }
            if artwork, let extraServer {
                let misses = await Self.walk(extraServer, from: extraServer.root) { rows in
                    await prepare(rows, extraServer)
                }
                failures += misses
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
                        server = try NetworkConnection(address: folder.root.absoluteString, kind: folder.kind,
                            user: login?.user ?? "", password: login?.password ?? "")
                        try await server.connect(encrypted: folder.encrypted)
                    }
                    guard generation == token else { return }
                    var batch = [LibraryHit]()
                    let errors = await Self.walk(server, from: folder.root) { rows in
                        guard self.generation == token else { return }
                        let media = rows.filter { $0.folder || NetworkBrowser.isVideo($0.url) }
                        batch.append(contentsOf: media.map { LibraryHit(share: folder, entry: $0) })
                        if artwork { await prepare(media, server) }
                    }
                    guard generation == token else { return }
                    if automaticSMB && folder.kind == .smb {
                        batches.append((server, batch.map(\.entry)))
                    }
                    if errors == 0 {
                        let paths = batch.map { hit in
                            IndexedPath(source: folder.id,
                                parts: Array(hit.entry.url.pathComponents.dropFirst(folder.root.pathComponents.count)),
                                folder: hit.entry.folder, revision: hit.entry.revision)
                        }
                        let snapshot = try await IndexDisk.shared.commit(paths, id: folder.id)
                        guard generation == token else { return }
                        if sessions[folder.id]?.server == nil { retain(server, for: folder) }
                        rows[folder.id] = snapshot
                        hits.removeAll { $0.share.id == folder.id }
                        hits.append(contentsOf: batch)
                        roots[folder.id] = folder.root
                        indexed.insert(folder.id)
                    }
                    else { failures += errors; unavailable.append(folder); indexed.remove(folder.id) }
                } catch {
                    guard generation == token else { return }
                    failures += 1
                    unavailable.append(folder)
                    indexed.remove(folder.id)
                }
            }
            for link in locations {
                guard generation == token else { return }
                status = "Scanning \(link.title)…"
                do {
                    let paths = try await Self.cloudRows(link)
                    try Task.checkCancellation()
                    let snapshot = try await IndexDisk.shared.commit(paths, id: link.id)
                    guard generation == token else { return }
                    rows[link.id] = snapshot
                    indexed.insert(link.id)
                    if artwork {
                        let (grant, _) = try await Task.detached { try CloudAccess.restore(link) }.value
                        for row in snapshot where !row.folder {
                            try Task.checkCancellation()
                            counts.add(await Self.filePreview(row, access: grant))
                            guard generation == token else { return }
                            if counts.total.isMultiple(of: 12) {
                                previewRevision += 1
                                status = counts.summary
                                execution?.report(counts.total)
                            }
                        }
                    }
                } catch {
                    guard generation == token else { return }
                    cloudFailures.append(link.title)
                    failures += 1
                    indexed.remove(link.id)
                }
            }
            guard generation == token else { return }
            // Publish search results before any automatic media reads.
            for (server, entries) in batches {
                status = "Checking SMB previews…"
                await prepare(entries, server)
                guard generation == token else { return }
            }
            if !targets.isEmpty || !locations.isEmpty {
                let scanned = Set(targets.map(\.id) + locations.map(\.id))
                _ = await Stills.shared.clean(active: nil, confirmed: completeRows.filter { scanned.contains($0.1) })
                guard generation == token else { return }
            }
            lastCounts = counts
            status = artwork || !batches.isEmpty ? counts.summary : "\(rows.values.reduce(0) { $0 + $1.count }) remote items indexed"
            if failures > 0 { status += " · \(failures) inaccessible locations" }
            if artwork || counts.generated > 0 { previewRevision += 1 }
            showPreviewResult = artwork
            directSession = nil
            preparing = false
            running = false
            job = nil
            execution?.finish(success: failures == 0 && counts.failed == 0)
            execution = nil
            let queued = pendingSMB
            pendingSMB.removeAll()
            refreshSMB(shares, ids: queued)
        }
    }
}


struct LibraryVideo: Identifiable {
    let id: String
    let title: String
    let source: String
    let added: Date
    var movie: Movie?
    var folder: SharedFolder?
    var link: CloudLink?
    var path: IndexedPath?

    func matches(_ video: WatchedVideo) -> Bool {
        if let movie { return video.shareID == nil && movie.id == video.movieID }
        if let link { return link.id == video.shareID && path?.id == video.cloud?.id }
        if let folder, let path { return folder.id == video.shareID && (try? path.url(in: folder.root)) == video.remote }
        return false
    }
}

extension MediaIndex {
    func videos(_ movies: [Movie], shares: [SharedFolder], links: [CloudLink]) -> [LibraryVideo] {
        LibrarySnapshot(rows: rows, imports: imports).videos(movies, shares: shares, links: links)
    }

    var snapshot: LibrarySnapshot { LibrarySnapshot(rows: rows, imports: imports) }
}

struct LibrarySnapshot {
    let rows: [UUID: [IndexedPath]]
    let imports: [String: Date]

    func filtered(_ movies: [Movie], shares: [SharedFolder], links: [CloudLink], rule: SmartRule,
                  labels: [String: String]) async -> [LibraryVideo] {
        let all = videos(movies, shares: shares, links: links)
        if rule.query.isEmpty && rule.source == "All" && rule.state == "Any status" { return all }
        return all.filter { !Task.isCancelled && rule.includes($0, labels: labels[$0.movie?.id ?? ""] ?? "") }
    }

    func videos(_ movies: [Movie], shares: [SharedFolder], links: [CloudLink]) -> [LibraryVideo] {
        var result = movies.map { movie in
            LibraryVideo(id: "local/" + movie.id, title: movie.title, source: "On device",
                         added: imports[movie.id] ?? .distantPast, movie: movie)
        }
        for folder in shares {
            for row in rows[folder.id] ?? [] where !row.folder {
                result.append(LibraryVideo(id: row.id, title: row.title, source: folder.title, added: row.discovered,
                                           folder: folder, path: row))
            }
        }
        for link in links {
            for row in rows[link.id] ?? [] where !row.folder {
                result.append(LibraryVideo(id: row.id, title: link.folder ? row.title : link.title,
                    source: link.provider.rawValue + (link.folder ? " · " + link.title : ""),
                    added: row.discovered, link: link, path: row))
            }
        }
        return result
    }
}

struct LibraryCover: View {
    let video: LibraryVideo
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var index: MediaIndex
    @State private var still: CGImage?

    var body: some View {
        ZStack {
            Dusk()
            if let movie = video.movie {
                Artwork(url: library.url(movie))
            } else if let path = video.path, video.link != nil {
                Artwork(url: path.artwork, poster: true)
            } else if let still {
                Color.clear.overlay { Image(decorative: still, scale: 1).resizable().scaledToFill() }.clipped()
            } else {
                Image(systemName: "film").font(.title).foregroundStyle(Cinema.lilac)
            }
        }.task(id: video.id + (video.path?.revision ?? "") + String(index.running)) {
            guard let path = video.path, let folder = video.folder, let url = try? path.url(in: folder.root) else { return }
            let entry = NetworkEntry(url: url, folder: false, revision: path.revision)
            var image = await Stills.shared.savedImage(entry, root: folder.root)
            if image == nil, let server = index.server(folder.id), !Task.isCancelled {
                image = await Stills.shared.frame(url, connection: server, revision: path.revision)
            }
            if !Task.isCancelled { still = image }
        }
    }
}

struct VideoDestination: View {
    let video: LibraryVideo
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        if let movie = video.movie {
            NavigationStack {
                Details(id: movie.id).toolbar { Button("Done") { dismiss() } }
            }
        } else if let link = video.link {
            CloudBrowser(selection: CloudSelection(link, target: video.path))
        } else if let folder = video.folder, let url = try? video.path?.url(in: folder.root) {
            NetworkBrowser(saved: folder, target: url, onFolder: { _, _ in })
        }
    }
}

struct SmartRule: Codable, Identifiable {
    var id = UUID()
    var name = ""
    var query = ""
    var source = "All"
    var state = "Any status"

    func includes(_ item: LibraryVideo, labels: String) -> Bool {
        let kind = item.movie != nil ? "Device" : (item.folder?.kind == .smb ? "SMB" : "Cloud")
        guard source == "All" || kind == source else { return false }
        switch state {
        case "Favorites": guard item.movie?.favorite == true else { return false }
        case "Watchlist": guard item.movie?.queued == true else { return false }
        case "Unwatched": guard item.movie?.watched == false && item.movie?.position == 0 else { return false }
        case "In progress": guard (item.movie?.position ?? 0) > 0 else { return false }
        default: break
        }
        let metadata = [item.title, item.source, item.movie?.collection ?? "", item.movie?.tags ?? "",
                        item.path?.parts.joined(separator: " ") ?? "", labels].joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { word in
            word.hasPrefix("-") && word.count > 1
                ? !metadata.localizedStandardContains(String(word.dropFirst()))
                : metadata.localizedStandardContains(String(word))
        }
    }
}

struct AllVideos: View {
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var cloud: CloudStore
    @State private var selected: LibraryVideo?
    @State private var query = ""
    @State private var source = "All"
    @State private var state = "Any status"
    @State private var naming = false
    @State private var name = ""
    @ObservedObject private var vision = VisualIndex.shared
    @State private var rows = [LibraryVideo]()
    @State private var playingList = false
    @State private var showGuide = false
    @State private var duplicates = false
    @State private var loading = true
    @AppStorage("smartRules") private var encoded = Data()

    private var rules: [SmartRule] { (try? JSONDecoder().decode([SmartRule].self, from: encoded)) ?? [] }

    private var collections: some View {
        Menu {
            Picker("On-device status", selection: $state) {
                ForEach(["Any status", "Favorites", "Watchlist", "Unwatched", "In progress"], id: \.self) { Text($0) }
            }
            Button("TV shows by season") { duplicates = false; showGuide = true }
            Button("Find duplicates") { duplicates = true; showGuide = true }
            Button("Play filtered videos in order", systemImage: "play.fill") { playingList = true }
                .disabled(rows.isEmpty || loading)
            Button("Save smart collection") { name = ""; naming = true }
            Button("Clear filters") { state = "Any status"; source = "All"; query = "" }
            ForEach(rules) { rule in
                Menu(rule.name) {
                    Button("Apply") { state = rule.state; source = rule.source; query = rule.query }
                    Button("Delete", role: .destructive) {
                        if let data = try? JSONEncoder().encode(rules.filter { $0.id != rule.id }) { encoded = data }
                    }
                }
            }
        } label: { Image(systemName: state == "Any status" ? "folder.badge.gearshape" : "line.3.horizontal.decrease.circle.fill") }
        .accessibilityLabel("Smart collections and filters")
        .alert("New smart collection", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") {
                let rule = SmartRule(name: name, query: query, source: source, state: state)
                if let data = try? JSONEncoder().encode([rule] + rules) { encoded = data }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Save the current filters. Use a minus sign to exclude a word, like -trailer.") }
    }

    var body: some View {
        let rule = SmartRule(query: query, source: source, state: state)
        let key = [String(index.revision), String(library.revision), String(vision.revision), query, source, state,
                   String(shares.items.hashValue), String(cloud.links.hashValue)]
        VStack(spacing: 8) {
            HStack {
                TextField("Filter videos", text: $query).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                collections
                Menu(source) {
                    Picker("Source", selection: $source) {
                        ForEach(["All", "Device", "SMB", "Cloud"], id: \.self) { Text($0) }
                    }
                }
                if index.running { ProgressView() }
                else { Button("Refresh", systemImage: "arrow.clockwise") { index.scan(shares, refresh: true) }.labelStyle(.iconOnly) }
            }.padding(.horizontal)
            if !index.cloudFailures.isEmpty || !index.unavailable.isEmpty {
                Text("Showing last known titles for " + (index.cloudFailures + index.unavailable.map(\.title)).joined(separator: ", "))
                    .font(.caption).foregroundStyle(Cinema.gold).padding(.horizontal)
            }
            if loading && rows.isEmpty { ProgressView("Preparing library…").frame(maxHeight: .infinity) }
            else if rows.isEmpty {
                ContentUnavailableView(index.running ? "Finding videos…" : "No videos here", systemImage: "film.stack",
                    description: Text("Change the filter or open Sources & imports to add a library."))
            } else {
                TitleGrid(rows, title: { $0.title }, location: query.isEmpty ? "all/" + source + state : nil) { video in
                    Button { selected = video } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            LibraryCover(video: video).aspectRatio(0.76, contentMode: .fit).modifier(ArtworkFrame(radius: 15))
                            Text(video.title).lineLimit(2).font(.subheadline.bold())
                            Text(video.source).font(.caption).foregroundStyle(Cinema.silver).lineLimit(1)
                        }
                    }.buttonStyle(.plain)
                }
            }
        }.task(id: key) {
            loading = true
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(130)) }
            guard !Task.isCancelled else { return }
            let result = await index.snapshot.filtered(library.movies, shares: shares.items, links: cloud.links,
                                                        rule: rule, labels: vision.words)
            guard !Task.isCancelled else { return }
            rows = result
            loading = false
        }
        .onChange(of: shares.items) { _, _ in rows = [] }
        .onChange(of: cloud.links) { _, _ in rows = [] }
        .sheet(item: $selected) { VideoDestination(video: $0) }
        .navigationDestination(isPresented: $showGuide) { GuideBrowser(videos: rows, duplicates: duplicates) }
        .fullScreenCover(isPresented: $playingList) {
            PlaylistScreen(videos: rows, presented: $playingList)
        }
    }
}

struct SearchThumbnail: View {
    enum Source {
        case local(URL)
        case network(LibraryHit)
        case cloud(CloudLink, IndexedPath)

        var key: String {
            switch self {
            case .local(let url): return url.absoluteString
            case .network(let hit): return hit.id + "|" + hit.entry.revision
            case .cloud(_, let row): return row.id + "|" + row.revision
            }
        }
    }

    let source: Source
    @EnvironmentObject private var index: MediaIndex
    @Environment(\.previewRevision) private var refresh
    @State private var image: CGImage?
    @State private var loadedKey = ""

    var body: some View {
        let key = source.key
        Dusk().overlay {
            if loadedKey == key, let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "film").font(.title2).foregroundStyle(Cinema.lilac)
            }
        }
        .frame(width: 112, height: 63)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
        .task(id: [key, String(refresh), String(index.running)]) {
            guard loadedKey != key || image == nil else { return }
            let still = await Self.load(source, index: index)
            guard !Task.isCancelled else { return }
            loadedKey = key
            image = still
        }
    }

    static func load(_ source: Source, index: MediaIndex) async -> CGImage? {
        let cache = Stills.shared
        switch source {
        case .local(let url):
            return await cache.frame(url)
        case .network(let hit):
            if let saved = await cache.savedImage(hit.entry, root: hit.share.root) { return saved }
            guard let server = index.server(hit.share.id) else { return nil }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return nil }
            return await cache.frame(hit.entry.url, connection: server, revision: hit.entry.revision)
        case .cloud(let link, let row):
            if let saved = await cache.cachedLocal(row.artwork) { return saved }
            // Use the resident-file check so searching never requests a cloud download.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return nil }
            guard let access = await Task.detached(priority: .utility, operation: {
                try? CloudAccess.restore(link).0
            }).value, !Task.isCancelled else { return nil }
            _ = await MediaIndex.filePreview(row, access: access)
            return await cache.cachedLocal(row.artwork)
        }
    }
}

struct LibrarySearch: View {
    @ObservedObject private var vision = VisualIndex.shared
    @EnvironmentObject private var index: MediaIndex
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var shares: SharedFolders
    @EnvironmentObject private var cloud: CloudStore
    @State private var query = ""
    @State private var selected: LibraryHit?
    @State private var cloudTarget: CloudSelection?
    let open: (SharedFolder, [URL]) -> Void

    @State private var results = LibraryResults()
    @State private var searching = false

    var body: some View {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
        let key = [String(index.revision), String(library.revision), String(vision.revision), query,
                   String(shares.items.hashValue), String(cloud.links.hashValue)]
        let folders = results.folders
        let local = results.local
        let matchesCloud = results.cloud
        let videos = results.videos
        List {
            CloudLinks(filter: query, showPreviews: true)
            if searching { ProgressView() }
            if !matchesCloud.isEmpty {
                Section("In cloud folders") {
                    ForEach(matchesCloud, id: \.1.id) { link, row in
                        Button { cloudTarget = CloudSelection(link, target: row) } label: {
                            HStack(spacing: 12) {
                                if row.folder { Image(systemName: "folder.fill") }
                                else { SearchThumbnail(source: .cloud(link, row)) }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.title).foregroundStyle(.primary).lineLimit(2)
                                    Text(link.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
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
                                SearchThumbnail(source: .local(library.url(movie)))
                                Text(movie.title)
                            }
                        }
                    }
                }
            }
            if !videos.isEmpty { Section("Network videos") { remoteRows(videos) } }
            if !searching && matchesCloud.isEmpty && folders.isEmpty && local.isEmpty && videos.isEmpty && !index.running && !cloud.links.contains(where: { query.isEmpty || ($0.title + " " + $0.provider.rawValue).localizedStandardContains(query) }) {
                ContentUnavailableView.search(text: query)
            }
        }
        .scrollContentBackground(.hidden)
        .background { NightBackdrop() }
        .searchable(text: $query, prompt: "Videos, folders, collections or tags")
        .task(id: key) {
            searching = true
            if !terms.isEmpty {
                do { try await Task.sleep(for: .milliseconds(125)) } catch { return }
            }
            let found = await LibraryResults.search(query, movies: library.movies, hits: index.hits,
                shares: shares.items, links: cloud.links, rows: index.rows, labels: vision.words)
            guard !Task.isCancelled else { return }
            results = found
            searching = false
        }
        .onChange(of: shares.items) { _, _ in results = LibraryResults() }
        .onChange(of: cloud.links) { _, _ in results = LibraryResults() }
        .task(id: terms.isEmpty) {
            if !terms.isEmpty { index.scan(shares) }
        }
        .sheet(item: $cloudTarget) { CloudBrowser(selection: $0) }
        .sheet(item: $selected, onDismiss: { if !terms.isEmpty { index.scan(shares) } }) { hit in
            NetworkBrowser(saved: hit.share, initial: hit.entry.folder ? hit.stack : [],
                           target: hit.entry.folder ? nil : hit.entry.url, onFolder: open)
        }
    }

    private func remoteRows(_ rows: [LibraryHit]) -> some View {
        ForEach(rows) { hit in
            Button { selected = hit } label: {
                HStack {
                    if hit.entry.folder { Image(systemName: "folder.fill") }
                    else { SearchThumbnail(source: .network(hit)) }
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
    @AppStorage("autoIndex") private var autoIndex = true
    @AppStorage("autoArtwork") private var automatic = true
    @AppStorage("fillScreen") private var fill = true
    @AppStorage("landscapePlayback") private var landscape = true
    @AppStorage("doubleTapSeek") private var taps = true
    @AppStorage("swipeDismiss") private var swipeDismiss = true
    @AppStorage("swipeVolume") private var swipes = true
    @AppStorage("brightnessGesture") private var brightness = false
    @AppStorage("showSkip") private var showSkip = true
    @AppStorage("frameControls") private var frameControls = true
    @AppStorage("seekEffects") private var seekEffects = true
    @AppStorage("hideDelay") private var delay = 4
    @AppStorage("captionSize") private var captionSize = 20.0
    @AppStorage("captionTop") private var top = false
    @AppStorage("captionYellow") private var yellow = false
    @State private var clearing = false

    var body: some View {
        Section("Video player") {
            Toggle("Lock fullscreen video to landscape on iPhone", isOn: $landscape)
            Toggle("Fill screen (crop edges)", isOn: $fill)
            Toggle("Double-tap to skip or pause", isOn: $taps)
            Toggle("Show skip buttons", isOn: $showSkip)
            Toggle("Frame buttons when paused (native)", isOn: $frameControls)
            Toggle("Animate native skips", isOn: $seekEffects)
            Toggle("Left of center · swipe for brightness", isOn: $brightness)
            Text("Swipe up in the center or on the right to browse videos in order. Swipe down on the tray to hide it.").font(.caption)
            Toggle("Left side · swipe for phone volume", isOn: $swipes)
            Toggle("Right side · swipe down to close", isOn: $swipeDismiss)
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
            Toggle("Refresh saved libraries on launch", isOn: $autoIndex)
            Toggle("Prepare previews automatically", isOn: $automatic)
            Text("Sceneo checks opened folders and connected SMB libraries for missing previews. With launch refresh enabled, it also checks saved SMB libraries when you open or return to Sceneo.").font(.caption)
            if index.running {
                Button("Stop scan") { index.cancel() }
            } else {
                Button("Prepare all thumbnails") {
                    index.scan(shares, local: library.movies.map { library.url($0) }, artwork: true, userInitiated: true)
                }
                Button("Refresh search index") { index.scan(shares, refresh: true) }
                Button("Clear library thumbnails", role: .destructive) { clearing = true }
            }
            if !index.status.isEmpty { Text(index.status).font(.footnote) }
            ForEach(index.unavailable) { folder in Text("Check access to \(folder.title)").font(.caption) }
        } header: { Text("Library and storage") } footer: {
            Text("Prepare all previews skips cached images and cloud-only Files videos. Network previews use data. Scans can continue while you switch apps, subject to iOS limits. Reopen Sceneo to resume a paused scan. For temporary connections, start from that browser. History covers are stored separately.")
        }
        .confirmationDialog("Remove saved library thumbnails?", isPresented: $clearing) {
            Button("Clear thumbnails", role: .destructive) { Task { await Stills.shared.clear() } }
        }
    }
}
