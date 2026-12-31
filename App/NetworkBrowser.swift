import SwiftUI
import UniformTypeIdentifiers

struct NetworkBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var preview: Preview
    @StateObject private var temporary = Library(memory: true)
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
        _kind = State(initialValue: saved == nil ? source : .smb)
    }
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var allowHTTP = false
    @State private var encrypted = true
    @State private var connection: NetworkConnection?
    @State private var folders = [URL]()
    @State private var entries = [NetworkEntry]()
    @State private var active: StreamSelection?
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var ids = [URL: String]()

    private struct StreamSelection: Identifiable {
        let library: Library
        let movie: Movie
        let stream: NetworkStream
        var id: String { movie.id }
    }

    var body: some View {
        NavigationStack {
            List {
                if let connection, let current = folders.last {
                    Section {
                        if folders.count > 1 {
                            Button("Parent folder", systemImage: "arrow.up") {
                                browse(connection, folders[folders.count - 2], up: true)
                            }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { browse(connection, current) }
                        if close == nil && saved == nil {
                            Button("Disconnect", role: .destructive) { reset() }
                        }
                    } header: { Text(current.host ?? "Server") }
                    Section(folders.count > 1 ? current.lastPathComponent : "Files") {
                        if entries.isEmpty { Text("Empty folder") }
                        TextField("Filter this folder", text: $search).autocorrectionDisabled()
                        let visible = search.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(search) }
                        if visible.isEmpty && !entries.isEmpty { Text("No matches") }
                        ForEach(visible) { entry in
                            let playable = kind != .smb || Self.isVideo(entry.url)
                            Button {
                                if entry.folder { browse(connection, entry.url) }
                                else { play(connection, entry.url) }
                            } label: {
                                if kind == .smb && playable && !entry.folder {
                                    HStack(spacing: 14) {
                                        Artwork(url: entry.url, connection: connection)
                                            .frame(width: 136, height: 77)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                        Text(entry.name).font(.headline).lineLimit(3)
                                            .multilineTextAlignment(.leading).foregroundStyle(.primary)
                                        Spacer(minLength: 0)
                                    }.padding(.vertical, 4)
                                } else {
                                    Label(entry.name, systemImage: entry.folder ? "folder.fill" : (playable ? "play.rectangle.fill" : "doc"))
                                        .lineLimit(2).padding(.vertical, 6)
                                }
                            }.disabled(!entry.folder && !playable)
                        }
                    }
                } else {
                    Section {
                        Picker("Source", selection: $kind) {
                            ForEach(SourceKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .disabled(saved != nil)
                        .onChange(of: kind) { _, _ in reset() }
                        TextField(placeholder, text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().disabled(saved != nil)
                        if kind == .smb { TextField("Library name (optional)", text: $label) }
                    } footer: {
                        Text(kind == .direct ? "Use a direct video file link with byte-range support. Playlists and website links aren’t supported." :
                                "Enter a folder address. Sceneo only lists and reads files.")
                    }
                    Section("Sign in if required") {
                        TextField("Username", text: $user)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password)
                        if kind == .smb {
                            Toggle("Remember sign-in in Keychain", isOn: $remember)
                            Toggle("Require SMB 3 encryption", isOn: $encrypted)
                            if !encrypted { Text("This may expose file contents. Only use a trusted network.").foregroundStyle(.orange) }
                        } else if address.lowercased().hasPrefix("http://") {
                            Toggle("Allow unencrypted local HTTP", isOn: $allowHTTP)
                            Text("Others on this network could read or modify traffic. Credentials require HTTPS.")
                                .foregroundStyle(.orange)
                        }
                    }
                    Section {
                        Button(kind == .direct ? "Stream video" : (kind == .smb && saved == nil ? "Add to Library" : "Connect")) { connect() }
                            .disabled(address.isEmpty)
                        if !ids.isEmpty {
                            Button("Clear network session", role: .destructive) { reset() }
                        }
                    } footer: {
                        Text(kind == .smb ? "Sceneo remembers this folder and your progress. Videos stay on the server and stream when opened." : "This session and its progress are temporary.")
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .id(folders.last)
            .disabled(operation != nil)
            .overlay {
                if operation != nil {
                    VStack(spacing: 14) {
                        ProgressView("Connecting…")
                        Button("Cancel") { cancel() }
                    }.padding(28).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .navigationTitle(folders.count > 1 ? (folders.last?.lastPathComponent ?? "Folder") : (share?.title ?? saved?.title ?? "Network"))
            .task {
                guard !started, let saved else { return }
                started = true
                label = saved.label
                address = saved.root.absoluteString
                encrypted = saved.encrypted
                remember = saved.remembered
                if saved.needsLogin {
                    guard let login = await shares.login(saved), !Task.isCancelled else { return }
                    user = login.user
                    password = login.password
                }
                connect(restoring: true)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let close {
                        Button("Libraries", systemImage: "chevron.left") { cancel(); close() }.labelStyle(.titleAndIcon)
                    } else { Button("Done") { cancel(); dismiss() } }
                }
            }
            .interactiveDismissDisabled(operation != nil)
            .fullScreenCover(item: $active) { selection in
                if share != nil {
                    NavigationStack {
                        Details(id: selection.id, stream: selection.stream)
                            .toolbar { Button("Done") { active = nil } }
                    }.environmentObject(selection.library)
                } else {
                    FullPlayer(movie: selection.movie, url: selection.stream.playbackURL, stream: selection.stream)
                        .environmentObject(selection.library)
                }
            }
        }
    }

    private static func isVideo(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return UTType(filenameExtension: ext)?.conforms(to: .movie) == true ||
            ["mp4", "mov", "m4v", "mkv", "avi", "webm", "mpg", "mpeg", "ts", "m2ts", "3gp"].contains(ext)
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

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        cancel()
        error = nil
        let key = generation
        operation = Task { @MainActor in
            defer { if generation == key { operation = nil } }
            do { try await work() }
            catch {
                guard generation == key, !Task.isCancelled else { return }
                self.error = (error as? ShareError)?.errorDescription ?? (error as? NetworkProblem ?? .connection).errorDescription
            }
        }
    }

    private func connect(restoring: Bool = false) {
        perform {
            let server = try NetworkConnection(address: address, kind: kind, user: user,
                                               password: password, allowHTTP: allowHTTP)
            try await server.connect(encrypted: encrypted)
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
                do { items = try await server.list(stack.last ?? server.root) }
                catch {
                    guard stack.count > 1, !Task.isCancelled else { throw error }
                    stack = [server.root]
                    items = try await server.list(server.root)
                }
                try Task.checkCancellation()
                if kind == .smb {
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
                if let share { onFolder(share, stack) }
                if let target { try await open(server, target) }
            }
        }
    }

    private func browse(_ server: NetworkConnection, _ url: URL, up: Bool = false) {
        perform {
            let items = try await server.list(url)
            try Task.checkCancellation()
            entries = items
            if url != folders.last {
                search = ""
                if up { folders.removeLast() } else { folders.append(url) }
                if let share { onFolder(share, folders) }
            }
        }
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
