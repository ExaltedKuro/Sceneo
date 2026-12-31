import SwiftUI

struct NetworkBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var preview: Preview
    @StateObject private var temporary = Library(memory: true)
    @State private var kind = SourceKind.direct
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
                        Button("Disconnect", role: .destructive) { reset() }
                    } header: { Text(current.host ?? "Server") }
                    Section(folders.count > 1 ? current.lastPathComponent : "Files") {
                        if entries.isEmpty { Text("Empty folder") }
                        ForEach(entries) { entry in
                            Button {
                                if entry.folder { browse(connection, entry.url) }
                                else { play(connection, entry.url) }
                            } label: {
                                Label(entry.name, systemImage: entry.folder ? "folder" : "play.rectangle")
                                    .lineLimit(2)
                            }
                        }
                    }
                } else {
                    Section {
                        Picker("Source", selection: $kind) {
                            ForEach(SourceKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .onChange(of: kind) { _, _ in reset() }
                        TextField(placeholder, text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text(kind == .direct ? "Use a direct video file link with byte-range support. Playlists and website links aren’t supported." :
                                "Enter a folder address. Sceneo only lists and reads files.")
                    }
                    Section("Sign in if required") {
                        TextField("Username", text: $user)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password)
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
                        Button(kind == .direct ? "Stream video" : "Connect") { connect() }
                            .disabled(address.isEmpty)
                        if !ids.isEmpty {
                            Button("Clear network session", role: .destructive) { reset() }
                        }
                    } footer: {
                        Text("Connection details, network bookmarks, subtitles and progress stay in memory until you disconnect or close this window.")
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(operation != nil)
            .overlay {
                if operation != nil {
                    VStack(spacing: 14) {
                        ProgressView("Connecting…")
                        Button("Cancel") { cancel() }
                    }.padding(28).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .navigationTitle("Network")
            .toolbar { Button("Done") { cancel(); dismiss() } }
            .interactiveDismissDisabled(operation != nil)
            .fullScreenCover(item: $active) { selection in
                FullPlayer(movie: selection.movie, url: selection.stream.playbackURL, stream: selection.stream)
                    .environmentObject(temporary)
            }
        }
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
                self.error = (error as? NetworkProblem ?? .connection).errorDescription
            }
        }
    }

    private func connect() {
        perform {
            let server = try NetworkConnection(address: address, kind: kind, user: user,
                                               password: password, allowHTTP: allowHTTP)
            try await server.connect(encrypted: encrypted)
            try Task.checkCancellation()
            if kind == .direct {
                try await open(server, server.root)
            } else {
                let items = try await server.list(server.root)
                try Task.checkCancellation()
                connection = server
                entries = items
                folders = [server.root]
                password = ""
            }
        }
    }

    private func browse(_ server: NetworkConnection, _ url: URL, up: Bool = false) {
        perform {
            let items = try await server.list(url)
            try Task.checkCancellation()
            entries = items
            if up { folders.removeLast() } else { folders.append(url) }
        }
    }

    private func play(_ server: NetworkConnection, _ url: URL) {
        perform { try await open(server, url) }
    }

    private func open(_ server: NetworkConnection, _ url: URL) async throws {
        let stream = try await server.open(url)
        try Task.checkCancellation()
        let id = ids[url] ?? UUID().uuidString
        let movie = try temporary.networkMovie(id: id, title: stream.title)
        ids[url] = id
        preview.stop()
        active = StreamSelection(movie: movie, stream: stream)
    }
}
