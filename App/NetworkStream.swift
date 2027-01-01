import Foundation
import AVFoundation
import UniformTypeIdentifiers
import AMSMB2

// Append URLSession's data chunks directly. Reject an ignored range before
// downloading its body, and bound chunked responses even without Content-Length.
final class OriginOnly: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Transfer {
        let limit: Int
        let result: CheckedContinuation<(Data, HTTPURLResponse), Error>
        var data = Data()
        var problem: NetworkProblem?

        init(_ limit: Int, _ result: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
            self.limit = limit
            self.result = result
        }
    }

    // Registration can race cancellation. Only the serial delegate queue mutates a body.
    private let lock = NSLock()
    private var transfers = [Int: Transfer]()

    func receive(_ task: URLSessionDataTask, limit: Int) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                lock.lock()
                transfers[task.taskIdentifier] = Transfer(limit, result)
                lock.unlock()
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            if self.lookup(task) != nil { task.cancel() }
        }
    }

    private func lookup(_ task: URLSessionTask) -> Transfer? {
        lock.lock()
        defer { lock.unlock() }
        return transfers[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        lookup(task)?.problem = .redirect
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = lookup(dataTask), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let listing = dataTask.originalRequest?.httpMethod == "PROPFIND"
        switch http.statusCode {
        case 300..<400: transfer.problem = .redirect
        case 401, 403: transfer.problem = .permission
        case 412: transfer.problem = .changed
        default:
            if http.statusCode != (listing ? 207 : 206) { transfer.problem = listing ? .listing : .unsupported }
            else if http.expectedContentLength > Int64(transfer.limit) { transfer.problem = .response }
        }
        if transfer.problem == nil { transfer.data.reserveCapacity(min(262144, transfer.limit)) }
        completionHandler(transfer.problem == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = lookup(dataTask), transfer.problem == nil else { return }
        guard data.count <= transfer.limit - transfer.data.count else {
            transfer.problem = .response
            dataTask.cancel()
            return
        }
        transfer.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let transfer = transfers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let transfer else { return }
        if let problem = transfer.problem { transfer.result.resume(throwing: problem) }
        else if let error { transfer.result.resume(throwing: error) }
        else if let response = task.response as? HTTPURLResponse {
            transfer.result.resume(returning: (transfer.data, response))
        } else { transfer.result.resume(throwing: NetworkProblem.response) }
    }
}

final class NetworkConnection {
    // A listing stays usable for this session. Its age only controls when to
    // check the server again, never whether navigation has to wait.
    final class Listing {
        let rows: [NetworkEntry]
        let requested: ContinuousClock.Instant
        init(_ rows: [NetworkEntry], requested: ContinuousClock.Instant) {
            self.rows = rows
            self.requested = requested
        }

        func needsRefresh(at now: ContinuousClock.Instant = .now) -> Bool {
            requested.duration(to: now) >= .seconds(3)
        }
    }
    // Keep recursive scans from evicting every folder the user just visited.
    private let listings = NSCache<NSURL, Listing>()
    private let visited = NSCache<NSURL, Listing>()
    private let listingLock = NSLock()

    func cachedListing(_ url: URL) -> Listing? {
        listingLock.lock()
        defer { listingLock.unlock() }
        let key = url as NSURL
        if let hit = visited.object(forKey: key) { return hit }
        guard let hit = listings.object(forKey: key) else { return nil }
        visited.setObject(hit, forKey: key, cost: max(1, hit.rows.count))
        return hit
    }

    private func store(_ listing: Listing, for url: URL) {
        listingLock.lock()
        defer { listingLock.unlock() }
        let key = url as NSURL
        // A scan can finish after a newer explicit refresh.
        let prior = visited.object(forKey: key)
        if let latest = prior ?? listings.object(forKey: key), latest.requested > listing.requested { return }
        let cost = max(1, listing.rows.count)
        listings.setObject(listing, forKey: key, cost: cost)
        if prior != nil { visited.setObject(listing, forKey: key, cost: cost) }
    }

    let root: URL
    let kind: SourceKind
    private let smb: SMB2Manager?
    private let receiver = OriginOnly()
    private let web: URLSession
    private let authorization: String?

    init(address: String, kind: SourceKind, user: String = "", password: String = "",
         allowHTTP: Bool = false) throws {
        guard user.isEmpty == password.isEmpty, !user.contains(":") else { throw NetworkProblem.credentials }
        let url = try NetworkPolicy.endpoint(address, kind: kind, allowHTTP: allowHTTP, hasCredentials: !user.isEmpty)
        root = url
        self.kind = kind
        listings.countLimit = 48
        listings.totalCostLimit = 20_000
        visited.countLimit = 48
        visited.totalCostLimit = 20_000
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 3
        web = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        if kind == .smb {
            let credential = user.isEmpty ? nil : URLCredential(user: user, password: password, persistence: .none)
            guard let manager = SMB2Manager(url: url, credential: credential) else { throw NetworkProblem.address }
            manager.timeout = 20
            smb = manager
            authorization = nil
        } else {
            smb = nil
            authorization = user.isEmpty ? nil : "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        }
    }

    deinit {
        web.invalidateAndCancel()
        smb?.disconnectShare(gracefully: false, completionHandler: nil)
    }

    @MainActor private var handshake: Task<Void, Error>?
    @MainActor func connectInBackground(encrypted: Bool) {
        handshake = Task { try await self.connect(encrypted: encrypted) }
    }
    @MainActor private func waitForConnection() async throws {
        if let handshake {
            try await handshake.value
            self.handshake = nil
        }
        try Task.checkCancellation()
    }
    func connect(encrypted: Bool = true) async throws {
        if let smb, let share = root.path.split(separator: "/").first {
            try await smb.connectShare(name: String(share), encrypted: encrypted)
        }
    }

    private func check(_ url: URL) throws {
        guard root.scheme == url.scheme, root.host == url.host, root.port == url.port,
              url.user == nil, url.password == nil, url.fragment == nil,
              (kind == .direct ? url == root : url.path.split(separator: "/").starts(with: root.path.split(separator: "/"))),
              !url.pathComponents.contains("..") else { throw NetworkProblem.address }
    }

    private func smbPath(_ url: URL) -> String {
        "/" + url.path.split(separator: "/").dropFirst().joined(separator: "/")
    }

    func list(_ url: URL) async throws -> [NetworkEntry] {
        try check(url)
        try await waitForConnection()
        let started = ContinuousClock.now
        let rows = try await readDirectory(url)
        try Task.checkCancellation()
        store(Listing(rows, requested: started), for: url)
        return rows
    }

    private func readDirectory(_ url: URL) async throws -> [NetworkEntry] {
        if let smb {
            let entries = try await smb.contentsOfDirectory(atPath: smbPath(url))
            return entries.compactMap { row -> NetworkEntry? in
                guard let name = row[.nameKey] as? String, !name.isEmpty,
                      ![".", ".."].contains(name), !name.contains("/"), !name.contains("\\"),
                      let type = row[.fileResourceTypeKey] as? URLFileResourceType,
                      type == .directory || type == .regular else { return nil }
                let folder = type == .directory
                let size = (row[.fileSizeKey] as? NSNumber)?.stringValue ?? ""
                let modified = (row[.contentModificationDateKey] as? Date).map { String($0.timeIntervalSince1970) } ?? ""
                return NetworkEntry(url: url.appendingPathComponent(name, isDirectory: folder), folder: folder,
                                    revision: "|" + size + "|" + modified)
            }.sorted {
                if $0.folder != $1.folder { return $0.folder }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        guard kind == .dav else { throw NetworkProblem.listing }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>"#.utf8)
        let (body, _) = try await send(request, limit: 2_097_152)
        return try DAVListing(base: url).parse(body)
    }

    private func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return try await receiver.receive(web.dataTask(with: request), limit: limit)
    }

    func open(_ url: URL) async throws -> NetworkStream {
        try check(url)
        try await waitForConnection()
        let length: Int64
        var revision: String?
        if let smb {
            let info = try await smb.attributesOfItem(atPath: smbPath(url))
            guard let size = (info[.fileSizeKey] as? NSNumber)?.int64Value, size > 0 else { throw NetworkProblem.response }
            length = size
            revision = (info[.contentModificationDateKey] as? Date).map { String($0.timeIntervalSince1970) }
        } else {
            let (_, size, etag) = try await fetch(url, range: 0..<1, revision: nil)
            length = size
            revision = etag
        }
        return NetworkStream(connection: self, url: url, length: length, revision: revision)
    }

    fileprivate func fetch(_ url: URL, range: Range<Int64>, revision: String?) async throws -> (Data, Int64, String?) {
        try check(url)
        guard range.lowerBound >= 0, !range.isEmpty, range.count <= 262144 else { throw NetworkProblem.response }
        try Task.checkCancellation()
        if let smb {
            let data: Data = try await smb.contents(atPath: smbPath(url), range: range, progress: nil)
            guard data.count == range.count else { throw NetworkProblem.changed }
            return (data, 0, nil)
        }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue(revision, forHTTPHeaderField: "If-Match")
        let (data, response) = try await send(request, limit: range.count)
        let tag = response.value(forHTTPHeaderField: "ETag")
        if let revision, let tag, revision != tag { throw NetworkProblem.changed }
        let total = try NetworkPolicy.total(response.value(forHTTPHeaderField: "Content-Range"), expected: range)
        guard data.count == range.count else { throw NetworkProblem.response }
        return (data, total, tag?.hasPrefix("\"") == true ? tag : nil)
    }
}

// AVFoundation receives a synthetic URL. Only this loader sees the real address.
final class NetworkStream: NSObject, AVAssetResourceLoaderDelegate {
    let length: Int64
    let playbackURL: URL
    let title: String
    private let connection: NetworkConnection?
    typealias ReadBytes = @MainActor (Range<Int64>) async throws -> Data
    private let cloudRead: ReadBytes?
    let source: URL
    private let revision: String?
    private var jobs = [ObjectIdentifier: Task<Void, Never>]()
    private var recent = [(range: Range<Int64>, bytes: Data)]()
    private final class PendingRead {
        let task: Task<Data, Error>
        var readers = Set<UUID>()
        init(_ task: Task<Data, Error>) { self.task = task }
    }
    private var pending = [Range<Int64>: PendingRead]()
    private var blockLimit = 2
    private static let block: Int64 = 262144

    // Up to 16 MiB during full playback. Retain more recently played ranges for short rewinds.
    @MainActor func enablePlaybackCache() { blockLimit = 64 }

    // Align playback reads so a nearby seek can reuse an earlier block.
    // Probes and artwork continue to request only the bytes they need.
    @MainActor private func chunk(_ range: Range<Int64>) async throws -> Data {
        guard blockLimit > 2, range.count > 4096 else { return try await read(range) }
        let base = range.lowerBound - range.lowerBound % Self.block
        let end = base + min(length - base, Self.block)
        let data = try await read(base..<end)
        if range.lowerBound == base && range.upperBound == end { return data }
        return data.subdata(in: Int(range.lowerBound - base)..<Int(range.upperBound - base))
    }

    private func boundary(_ start: Int64, _ end: Int64) -> Int64 {
        start + min(end - start, Self.block - start % Self.block)
    }

    init(connection: NetworkConnection? = nil, url: URL, length: Int64, revision: String?, read: ReadBytes? = nil) {
        self.cloudRead = read
        self.connection = connection
        self.source = url
        self.length = length
        self.revision = revision
        title = url.lastPathComponent.isEmpty ? "Network video" : url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let suffix = ["mp4","mov","m4v","mp3","m4a"].contains(ext) ? ext : "mp4"
        playbackURL = URL(string: "sceneo-media://stream/\(UUID().uuidString).\(suffix)")!
    }

    var root: URL { connection?.root ?? source.deletingLastPathComponent() }
    var mediaID: String { source.absoluteString + "|" + String(length) + "|" + (revision ?? "") }

    func previewStream() -> NetworkStream {
        NetworkStream(connection: connection, url: source, length: length, revision: revision, read: cloudRead)
    }

    // Only use siblings explicitly returned in the authenticated directory listing.
    @MainActor func companion(_ suffixes: [String], limit: Int) async -> Data? {
        guard let connection, connection.kind != .direct,
              let listing = connection.cachedListing(source.deletingLastPathComponent()) else { return nil }
        let stem = source.deletingPathExtension().lastPathComponent
        let names = Set(suffixes.map { (stem + $0).lowercased() })
        guard let file = listing.rows.first(where: { !$0.folder && names.contains($0.name.lowercased()) }),
              let stream = try? await connection.open(file.url) else { return nil }
        defer { stream.cancel() }
        guard stream.length > 0, stream.length <= Int64(limit) else { return nil }
        var data = Data()
        while data.count < Int(stream.length) {
            let offset = Int64(data.count)
            guard !Task.isCancelled, let part = try? await stream.read(offset..<min(offset + 262144, stream.length)),
                  !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }

    func asset() -> AVURLAsset {
        let media = AVURLAsset(url: playbackURL)
        media.resourceLoader.setDelegate(self, queue: .main)
        return media
    }

    @MainActor func read(_ range: Range<Int64>) async throws -> Data {
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= length else { throw NetworkProblem.response }
        try Task.checkCancellation()
        if let index = recent.lastIndex(where: { $0.range.lowerBound <= range.lowerBound && $0.range.upperBound >= range.upperBound }) {
            let hit = recent.remove(at: index)
            recent.append(hit)
            if hit.range == range { return hit.bytes }
            let start = Int(range.lowerBound - hit.range.lowerBound)
            return hit.bytes.subdata(in: start..<(start + range.count))
        }
        guard blockLimit > 2 else { return try await fetchBlock(range) }
        let read = pending[range] ?? PendingRead(Task { @MainActor in try await self.fetchBlock(range) })
        pending[range] = read
        let reader = UUID()
        read.readers.insert(reader)
        defer { release(range, read, reader) }
        return try await withTaskCancellationHandler {
            let data = try await read.task.value
            try Task.checkCancellation()
            return data
        } onCancel: {
            Task { @MainActor in self.release(range, read, reader) }
        }
    }

    @MainActor private func release(_ range: Range<Int64>, _ read: PendingRead, _ reader: UUID) {
        guard pending[range] === read else { return }
        read.readers.remove(reader)
        if read.readers.isEmpty {
            pending[range] = nil
            read.task.cancel()
        }
    }

    @MainActor private func fetchBlock(_ range: Range<Int64>) async throws -> Data {
        let started = ProcessInfo.processInfo.systemUptime
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let data: Data
                let size: Int64
                if let cloudRead {
                    data = try await cloudRead(range)
                    guard data.count == range.count else { throw NetworkProblem.changed }
                    size = length
                } else if let connection {
                    (data, size, _) = try await connection.fetch(source, range: range, revision: revision)
                } else { throw NetworkProblem.connection }
                try Task.checkCancellation()
                guard size == 0 || size == length else { throw NetworkProblem.changed }
                StreamStats.shared.sample(data.count, elapsed: ProcessInfo.processInfo.systemUptime - started)
                if recent.count == blockLimit { recent.removeFirst() }
                recent.append((range, data))
                return data
            } catch let error as URLError where attempt < 2 &&
                [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(error.code) {
                try await Task.sleep(for: .milliseconds((250 << attempt) + Int.random(in: 0...100)))
            }
        }
        throw NetworkProblem.connection
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let key = ObjectIdentifier(request)
        jobs[key] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.jobs[key] = nil }
            do {
                if let info = request.contentInformationRequest {
                    info.contentType = UTType(filenameExtension: self.playbackURL.pathExtension)?.identifier
                    info.contentLength = self.length
                    info.isByteRangeAccessSupported = true
                }
                if let data = request.dataRequest {
                    var offset = data.currentOffset
                    let end = data.requestsAllDataToEndOfResource ? self.length :
                        min(self.length, data.requestedOffset + Int64(data.requestedLength))
                    while offset < end {
                        try Task.checkCancellation()
                        let next = self.boundary(offset, end)
                        let following = self.boundary(next, end)
                        let firstRange = offset..<next
                        // Keep one more requested block in flight while delivering
                        // the first, with structured cancellation on seek.
                        if self.blockLimit > 2 && next < following {
                            async let ahead = self.chunk(next..<following)
                            let bytes = try await self.chunk(firstRange)
                            try Task.checkCancellation()
                            guard !request.isCancelled else { return }
                            data.respond(with: bytes)
                            let second = try await ahead
                            try Task.checkCancellation()
                            guard !request.isCancelled else { return }
                            data.respond(with: second)
                            offset = following
                        } else {
                            let bytes = try await self.chunk(firstRange)
                            try Task.checkCancellation()
                            guard !request.isCancelled else { return }
                            data.respond(with: bytes)
                            offset = next
                        }
                    }
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: NetworkProblem.connection) }
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func cancel() {
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        for read in pending.values { read.task.cancel() }
        pending.removeAll()
        recent.removeAll()
        blockLimit = 2
    }
}
