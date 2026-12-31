import Foundation
import AVFoundation
import UniformTypeIdentifiers
import AMSMB2

private final class OriginOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class NetworkConnection {
    let root: URL
    let kind: SourceKind
    private let smb: SMB2Manager?
    private let web: URLSession
    private let authorization: String?

    init(address: String, kind: SourceKind, user: String = "", password: String = "",
         allowHTTP: Bool = false) throws {
        guard user.isEmpty == password.isEmpty, !user.contains(":") else { throw NetworkProblem.credentials }
        let url = try NetworkPolicy.endpoint(address, kind: kind, allowHTTP: allowHTTP, hasCredentials: !user.isEmpty)
        root = url
        self.kind = kind
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 3
        web = URLSession(configuration: config, delegate: OriginOnly(), delegateQueue: nil)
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
        let (bytes, response) = try await send(request)
        guard response.statusCode == 207 else { bytes.task.cancel(); throw NetworkProblem.listing }
        let body = try await collect(bytes, limit: 2_097_152)
        return try DAVListing(base: url).parse(body)
    }

    private func send(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var request = request
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, result) = try await web.bytes(for: request)
        guard let response = result as? HTTPURLResponse else { bytes.task.cancel(); throw NetworkProblem.response }
        switch response.statusCode {
        case 300..<400: bytes.task.cancel(); throw NetworkProblem.redirect
        case 401, 403: bytes.task.cancel(); throw NetworkProblem.permission
        case 412: bytes.task.cancel(); throw NetworkProblem.changed
        default: return (bytes, response)
        }
    }

    private func collect(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        defer { bytes.task.cancel() }
        var data = Data()
        data.reserveCapacity(min(262144, limit))
        for try await byte in bytes {
            guard data.count < limit else { throw NetworkProblem.response }
            data.append(byte)
        }
        return data
    }

    func open(_ url: URL) async throws -> NetworkStream {
        try check(url)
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
        let (bytes, response) = try await send(request)
        guard response.statusCode == 206 else { bytes.task.cancel(); throw NetworkProblem.unsupported }
        let tag = response.value(forHTTPHeaderField: "ETag")
        if let revision, let tag, revision != tag { bytes.task.cancel(); throw NetworkProblem.changed }
        let total: Int64
        do {
            total = try NetworkPolicy.total(response.value(forHTTPHeaderField: "Content-Range"), expected: range)
        } catch { bytes.task.cancel(); throw error }
        let data = try await collect(bytes, limit: range.count)
        guard data.count == range.count else { throw NetworkProblem.response }
        return (data, total, tag?.hasPrefix("\"") == true ? tag : nil)
    }
}

// AVFoundation receives a synthetic URL. Only this loader sees the real address.
final class NetworkStream: NSObject, AVAssetResourceLoaderDelegate {
    let length: Int64
    let playbackURL: URL
    let title: String
    private let connection: NetworkConnection
    let source: URL
    private let revision: String?
    private var jobs = [ObjectIdentifier: Task<Void, Never>]()
    private var recent: (range: Range<Int64>, bytes: Data)?

    fileprivate init(connection: NetworkConnection, url: URL, length: Int64, revision: String?) {
        self.connection = connection
        self.source = url
        self.length = length
        self.revision = revision
        title = url.lastPathComponent.isEmpty ? "Network video" : url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let suffix = ["mp4","mov","m4v","mp3","m4a"].contains(ext) ? ext : "mp4"
        playbackURL = URL(string: "sceneo-media://stream/\(UUID().uuidString).\(suffix)")!
    }

    var root: URL { connection.root }
    var mediaID: String { source.absoluteString + "|" + String(length) + "|" + (revision ?? "") }

    func previewStream() -> NetworkStream {
        NetworkStream(connection: connection, url: source, length: length, revision: revision)
    }

    func asset() -> AVURLAsset {
        let media = AVURLAsset(url: playbackURL)
        media.resourceLoader.setDelegate(self, queue: .main)
        return media
    }

    @MainActor func read(_ range: Range<Int64>) async throws -> Data {
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= length else { throw NetworkProblem.response }
        try Task.checkCancellation()
        if let recent, recent.range.lowerBound <= range.lowerBound, recent.range.upperBound >= range.upperBound {
            let start = Int(range.lowerBound - recent.range.lowerBound)
            return recent.bytes.subdata(in: start..<(start + range.count))
        }
        for attempt in 0...2 {
            do {
                let (data, size, _) = try await connection.fetch(source, range: range, revision: revision)
                try Task.checkCancellation()
                guard size == 0 || size == length else { throw NetworkProblem.changed }
                recent = (range, data)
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
                        let next = offset + min(end - offset, 262144)
                        let chunk = try await self.read(offset..<next)
                        try Task.checkCancellation()
                        guard !request.isCancelled else { return }
                        data.respond(with: chunk)
                        offset = next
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
        recent = nil
    }
}
