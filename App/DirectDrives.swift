import SwiftUI
import AuthenticationServices
import CryptoKit
import MEGASdk

struct DriveEntry: Identifiable {
    let id: String
    let name: String
    let folder: Bool
    let bytes: Int64
    var url: URL {
        URL(string: "sceneo-drive://item/")!.appendingPathComponent(id).appendingPathComponent(name)
    }
}

@MainActor protocol AccountDrive: AnyObject {
    func list(_ parent: String?) async throws -> [DriveEntry]
    func read(_ file: DriveEntry, _ range: Range<Int64>) async throws -> Data
    func signOut()
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class GoogleDrive: NSObject, AccountDrive, ASWebAuthenticationPresentationContextProviding {
    private var authentication: ASWebAuthenticationSession?
    private let web = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let receiver = OriginOnly()
    private lazy var media = URLSession(configuration: .ephemeral, delegate: receiver, delegateQueue: nil)
    private var token = ""
    private var refresh = ""
    private var expires = Date.distantPast
    private var client = ""
    private weak var window: UIWindow?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window ?? ASPresentationAnchor()
    }

    static func encoded(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
    }

    static func scheme(_ client: String) throws -> String {
        let suffix = ".apps.googleusercontent.com"
        guard client.hasSuffix(suffix), client.count > suffix.count,
              client.dropLast(suffix.count).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            throw NetworkProblem.credentials
        }
        return client.split(separator: ".").reversed().joined(separator: ".")
    }

    private func authorize(_ url: URL, scheme: String) async throws -> URL {
        defer { authentication = nil }
        return try await withCheckedThrowingContinuation { completion in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback { completion.resume(returning: callback) }
                else { completion.resume(throwing: error ?? NetworkProblem.credentials) }
            }
            authentication = session
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            if !session.start() { completion.resume(throwing: NetworkProblem.connection) }
        }
    }

    func login(_ id: String) async throws {
        let scheme = try Self.scheme(id)
        client = id
        window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }?.keyWindow
        guard window != nil else { throw NetworkProblem.connection }
        let callback = scheme + ":/oauthredirect"
        let verifier = Self.encoded(Data((0..<48).map { _ in UInt8.random(in: 0...255) }))
        let challenge = Self.encoded(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = UUID().uuidString
        var auth = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        auth.queryItems = ["client_id":id, "redirect_uri":callback, "response_type":"code",
            "scope":"https://www.googleapis.com/auth/drive.readonly", "state":state, "code_challenge":challenge,
            "code_challenge_method":"S256", "access_type":"offline", "prompt":"select_account"].map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = auth.url else { throw NetworkProblem.address }
        let result = try await authorize(url, scheme: scheme)
        let params = URLComponents(url: result, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard result.scheme == scheme, result.host == nil, result.path == "/oauthredirect",
              params.first(where: { $0.name == "state" })?.value == state,
              let code = params.first(where: { $0.name == "code" })?.value else { throw NetworkProblem.credentials }
        try await exchange(["client_id":id, "code":code, "code_verifier":verifier, "grant_type":"authorization_code", "redirect_uri":callback])
    }

    private func exchange(_ fields: [String:String]) async throws {
        struct Tokens: Decodable { let access_token: String; let expires_in: Double; let refresh_token: String? }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var parts = URLComponents()
        parts.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, response) = try await web.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw NetworkProblem.credentials }
        let tokens = try JSONDecoder().decode(Tokens.self, from: data)
        token = tokens.access_token
        expires = Date().addingTimeInterval(tokens.expires_in - 60)
        refresh = tokens.refresh_token ?? refresh
    }

    private func request(_ url: URL) async throws -> URLRequest {
        if expires <= Date() {
            guard !refresh.isEmpty else { throw NetworkProblem.credentials }
            try await exchange(["client_id":client, "refresh_token":refresh, "grant_type":"refresh_token"])
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    func list(_ parent: String?) async throws -> [DriveEntry] {
        struct File: Decodable { let id, name, mimeType: String; let size: String? }
        struct Page: Decodable { let files: [File]; let nextPageToken: String? }
        var result = [DriveEntry]()
        var page: String?
        repeat {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            url.queryItems = [URLQueryItem(name: "q", value: "'\(parent ?? "root")' in parents and trashed = false"),
                              URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size)"),
                              URLQueryItem(name: "pageSize", value: "500")]
            if let page { url.queryItems?.append(URLQueryItem(name: "pageToken", value: page)) }
            let (data, response) = try await web.data(for: request(url.url!))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw NetworkProblem.permission }
            let decoded = try JSONDecoder().decode(Page.self, from: data)
            for file in decoded.files where file.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
                result.append(DriveEntry(id: file.id, name: file.name, folder: file.mimeType == "application/vnd.google-apps.folder",
                                         bytes: Int64(file.size ?? "") ?? 0))
            }
            page = decoded.nextPageToken
        } while page != nil
        return result
    }

    func read(_ file: DriveEntry, _ range: Range<Int64>) async throws -> Data {
        guard let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media") else { throw NetworkProblem.address }
        var query = try await request(url)
        query.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, http) = try await receiver.receive(media.dataTask(with: query), limit: range.count)
        guard try NetworkPolicy.total(http.value(forHTTPHeaderField: "Content-Range") ?? "", expected: range) == file.bytes else {
            throw NetworkProblem.changed
        }
        return data
    }

    func signOut() {
        authentication?.cancel()
        web.invalidateAndCancel()
        media.invalidateAndCancel()
        token = ""
        refresh = ""
    }
}

private final class MegaRequest: NSObject, MEGARequestDelegate {
    let completion: CheckedContinuation<Void, Error>
    init(_ completion: CheckedContinuation<Void, Error>) { self.completion = completion }
    func onRequestFinish(_ api: MEGASdk, request: MEGARequest, error: MEGAError) {
        if error.value == 0 { completion.resume() }
        else { completion.resume(throwing: NetworkProblem.credentials) }
    }
}

private final class MegaBytes: NSObject, MEGATransferDelegate, @unchecked Sendable {
    let limit: Int
    private var bytes = Data()
    private let lock = NSLock()
    private var completion: CheckedContinuation<Data, Error>?
    private var cancelled = false

    init(_ count: Int) { limit = count }
    func register(_ callback: CheckedContinuation<Data, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { callback.resume(throwing: CancellationError()); return false }
        completion = callback
        return true
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let callback = completion
        completion = nil
        lock.unlock()
        callback?.resume(throwing: CancellationError())
    }
    func onTransferData(_ api: MEGASdk, transfer: MEGATransfer, buffer: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, buffer.count <= limit - bytes.count else { return false }
        bytes.append(buffer)
        return true
    }
    func onTransferFinish(_ api: MEGASdk, transfer: MEGATransfer, error: MEGAError) {
        lock.lock()
        defer { lock.unlock() }
        defer { completion = nil }
        if error.value == 0 && bytes.count == limit { completion?.resume(returning: bytes) }
        else { completion?.resume(throwing: NetworkProblem.connection) }
    }
}

@MainActor final class MegaDrive: AccountDrive {
    private var sdk: MEGASdk?
    func login(key: String, email: String, password: String, pin: String) async throws {
        MEGASdk.setLogToConsole(false)
        guard let api = MEGASdk(appKey: key, userAgent: "Sceneo/1.0") else { throw NetworkProblem.credentials }
        sdk = api
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let request = MegaRequest(continuation)
            if pin.isEmpty { api.login(withEmail: email, password: password, delegate: request) }
            else { api.multiFactorAuthLogin(withEmail: email, password: password, pin: pin, delegate: request) }
        }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            api.fetchNodes(with: MegaRequest(continuation))
        }
    }

    func list(_ parent: String?) async throws -> [DriveEntry] {
        guard let sdk else { throw NetworkProblem.connection }
        let folder = parent == nil ? sdk.rootNode : UInt64(parent ?? "").flatMap { sdk.node(forHandle: $0) }
        guard let folder else { throw NetworkProblem.listing }
        let nodes = sdk.children(forParent: folder)
        return (0..<nodes.size).compactMap { i in
            guard let node = nodes.node(at: i), let name = node.name else { return nil }
            return DriveEntry(id: String(node.handle), name: name, folder: node.isFolder(), bytes: node.size?.int64Value ?? 0)
        }
    }

    func read(_ file: DriveEntry, _ range: Range<Int64>) async throws -> Data {
        guard let sdk, let handle = UInt64(file.id), let node = sdk.node(forHandle: handle),
              node.size?.int64Value == file.bytes else { throw NetworkProblem.changed }
        let reader = MegaBytes(range.count)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard reader.register(continuation) else { return }
                sdk.startStreamingNode(node, startPos: NSNumber(value: range.lowerBound),
                                       size: NSNumber(value: range.count), delegate: reader)
            }
        } onCancel: { reader.cancel() }
    }

    func signOut() {
        sdk?.logout()
        sdk = nil
    }
}

struct DirectDriveView: View {
    let provider: CloudProvider
    @EnvironmentObject private var index: MediaIndex
    @State private var sessionID = UUID()
    @State private var drive: (any AccountDrive)?
    @State private var key = ""
    @State private var email = ""
    @State private var password = ""
    @State private var pin = ""
    @State private var entries = [DriveEntry]()
    @StateObject private var motion = FolderMotion()
    @State private var path = [DriveEntry]()
    @State private var error = ""
    @State private var busy = false
    @State private var video: DriveEntry?
    @State private var query = ""
    @State private var work: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if busy && entries.isEmpty && path.isEmpty { ProgressView("Connecting to \(provider.rawValue)…") }
            else if drive == nil { login }
            else {
                browser.disabled(busy)
                    .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: Circle()) } }
                    .folderStage(motion, enabled: !busy && !path.isEmpty) { load(Array(path.dropLast())) }
            }
        }
        .navigationBarBackButtonHidden(!path.isEmpty)
        .navigationTitle(path.last?.name ?? provider.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !path.isEmpty {
                ToolbarItem(placement: .topBarLeading) { Button("Up") { load(Array(path.dropLast())) } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if drive != nil || busy { Button("Sign out") { close() } }
            }
        }
        .alert("Drive unavailable", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("OK") {}
        } message: { Text(error) }
        .fullScreenCover(item: $video) { entry in
            if let drive {
                DirectDriveMovie(entry: entry, entries: entries, drive: drive, provider: provider, sessionID: sessionID)
            }
        }
        .onDisappear { if video == nil { close() } }
    }

    private var login: some View {
        Form {
            Section("App registration") {
                if provider == .google {
                    TextField("iOS OAuth client ID", text: $key)
                    Text("Use a Google iOS client registered for \(Bundle.main.bundleIdentifier ?? "Sceneo") with Drive API enabled. Sign in on Google’s page to grant read-only access.")
                } else {
                    SecureField("MEGA application key", text: $key)
                    TextField("Email", text: $email).keyboardType(.emailAddress)
                    SecureField("MEGA password", text: $password)
                    SecureField("Two-factor code, if enabled", text: $pin).keyboardType(.numberPad)
                }
            }.textInputAutocapitalization(.never).autocorrectionDisabled()
            Section {
                Button("Connect to " + provider.rawValue) { load([]) }
                    .disabled(key.isEmpty || (provider == .mega && (email.isEmpty || password.isEmpty)))
            } footer: {
                Text("Direct access lasts for this session. You can also go back and choose a folder through Files without developer credentials.")
            }
        }
    }

    private var browser: some View {
        let rows = entries.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        return VStack {
            PreviewBatchButton(drive: drive, session: sessionID)
            TextField("Find in this folder", text: $query).textFieldStyle(.roundedBorder).padding(.horizontal)
            if rows.isEmpty { ContentUnavailableView("No items", systemImage: "folder") }
            else {
                TitleGrid(rows, title: { $0.name }, folder: { $0.folder }, motion: motion,
                          location: query.isEmpty ? sessionID.uuidString + (path.last?.id ?? "") : nil) { entry in
                    let playable = entry.bytes > 0 && NetworkBrowser.isVideo(entry.url)
                    Button {
                        if entry.folder { load(path + [entry]) }
                        else { video = entry }
                    } label: {
                        if playable {
                            GalleryTile(title: entry.name, icon: nil, url: entry.poster(sessionID).artwork, poster: true)
                        } else {
                            GalleryTile(title: entry.name, icon: entry.folder ? "folder" : "doc", url: entry.url)
                        }
                    }.disabled(!entry.folder && !playable)
                }.id(path.last?.id)
            }
        }.background { NightBackdrop() }
    }

    private func load(_ next: [DriveEntry]) {
        guard !busy else { return }
        busy = true
        let signedIn = drive != nil
        let service: any AccountDrive = drive ?? (provider == .google ? GoogleDrive() as any AccountDrive : MegaDrive())
        drive = service
        work = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                if !signedIn {
                    defer { password = ""; pin = "" }
                    if let google = service as? GoogleDrive { try await google.login(key) }
                    if let mega = service as? MegaDrive { try await mega.login(key: key, email: email, password: password, pin: pin) }
                }
                let rows = try await service.list(next.last?.id)
                try Task.checkCancellation()
                if let previous = path.last, next.count < path.count {
                    query = motion.leave(previous.id)
                } else if let folder = next.last, next.count > path.count {
                    motion.enter(folder.id, title: folder.name, filter: query)
                    query = ""
                }
                entries = rows
                path = next
            } catch {
                guard !Task.isCancelled else { return }
                if !signedIn { service.signOut(); drive = nil }
                self.error = "Check the app registration, account permissions, connection and sign-in details."
            }
        }
    }

    private func close() {
        work?.cancel()
        index.closeDrive(sessionID)
        sessionID = UUID()
        drive?.signOut()
        drive = nil
        entries = []
        path = []
        busy = false
        password = ""
        pin = ""
        key = ""
        email = ""
    }
}

private struct DirectDriveMovie: View {
    let entry: DriveEntry
    let entries: [DriveEntry]
    let drive: any AccountDrive
    let provider: CloudProvider
    let sessionID: UUID
    @State private var selected: PlayItem?
    @Environment(\.dismiss) private var dismiss

    private func make(_ file: DriveEntry) throws -> PlayItem {
        let library = Library(memory: true)
        let movie = try library.networkMovie(id: file.id, title: file.name)
        let stream = NetworkStream(url: file.url, length: file.bytes, revision: nil) { range in
            try await drive.read(file, range)
        }
        return PlayItem(movie: movie, library: library, url: stream.playbackURL, stream: stream)
    }

    private var queue: PlayQueue {
        let files = entries.filter { !$0.folder && $0.bytes > 0 && NetworkBrowser.isVideo($0.url) }
        let lookup = Dictionary(files.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        var queue = PlayQueue(files.map(\.url)) { url in
            guard let file = lookup[url] else { throw NetworkProblem.changed }
            return try make(file)
        }
        queue.poster = { lookup[$0]?.poster(sessionID).artwork }
        queue.makePreview = { url in
            guard let file = lookup[url] else { return nil }
            let source = NetworkStream(url: file.url, length: file.bytes, revision: nil) { range in
                try await drive.read(file, range)
            }
            return await Stills.shared.frame(file.url, stream: source, cloud: file.poster(sessionID))
        }
        return queue
    }

    var body: some View {
        NavigationStack {
            Group {
                if let selected {
                    Details(id: selected.movie.id, stream: selected.stream, temporary: true, sourceLabel: provider.rawValue, queue: queue)
                        .environmentObject(selected.library)
                } else { Text("Preparing video…") }
            }.toolbar { Button("Done") { dismiss() } }
        }.task { if selected == nil { selected = try? make(entry) } }
    }
}
