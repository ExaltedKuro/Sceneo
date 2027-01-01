import SwiftUI
import Security

struct SharedFolder: Codable, Identifiable, Hashable {
    let id: UUID
    let root: URL
    let label: String
    var hidden: Bool? = nil
    let encrypted: Bool
    let needsLogin: Bool
    let remembered: Bool
    var cacheID: UUID? = nil

    var kind: SourceKind { root.scheme?.lowercased() == "https" ? .dav : .smb }
    var title: String { label.isEmpty ? root.lastPathComponent : label }

    static var base: URL { URL.applicationSupportDirectory.appending(path: "Sceneo/Shares") }
    var database: URL { Self.base.appending(path: id.uuidString + ".sqlite") }
}

struct ShareLogin: Codable {
    let root: URL
    let user: String
    let password: String
    let encrypted: Bool
}

private enum ShareKeychain {
    static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Sceneo.SMB",
         kSecAttrAccount as String: id.uuidString]
    }

    static func store(_ login: ShareLogin, id: UUID) throws {
        var fields = query(id)
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        fields[kSecValueData as String] = try JSONEncoder().encode(login)
        guard SecItemAdd(fields as CFDictionary, nil) == errSecSuccess else { throw ShareError.keychain }
    }

    static func read(_ share: SharedFolder) -> ShareLogin? {
        var fields = query(share.id)
        fields[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(fields as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let login = try? JSONDecoder().decode(ShareLogin.self, from: data),
              login.root.absoluteString == share.root.absoluteString, login.encrypted == share.encrypted else { return nil }
        return login
    }

    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ShareError.keychain }
    }
}

enum ShareError: LocalizedError {
    case keychain, save
    var errorDescription: String? {
        switch self {
        case .keychain: return "Keychain is unavailable. Unlock the device or turn off Remember sign-in and retry."
        case .save: return "Could not update the saved folders. Check available storage."
        }
    }
}

@MainActor final class SharedFolders: ObservableObject {
    @Published private(set) var allLocations = [SharedFolder]()
    @Published var error: String?
    private let index = SharedFolder.base.appending(path: "folders.json")
    private var readable = true

    init() {
        do {
            var folder = SharedFolder.base
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            if FileManager.default.fileExists(atPath: index.path) {
                allLocations = try JSONDecoder().decode([SharedFolder].self, from: Data(contentsOf: index))
            }
        } catch {
            readable = false
            self.error = "Could not read the saved folders. Unlock the device and reopen Sceneo."
        }
    }

    func login(_ share: SharedFolder) async -> ShareLogin? {
        guard share.remembered else { return nil }
        return await Task.detached { ShareKeychain.read(share) }.value
    }

    private func write(_ next: [SharedFolder]) throws {
        guard readable else { throw ShareError.save }
        do {
            try JSONEncoder().encode(next).write(to: index, options: [.atomic, .completeFileProtection])
            allLocations = next
        } catch { throw ShareError.save }
    }

    // Only called after the server has returned a valid folder listing.
    func save(root: URL, label: String, encrypted: Bool, user: String, password: String,
              remember: Bool) throws -> SharedFolder {
        guard ["smb", "https"].contains(root.scheme?.lowercased() ?? ""), root.user == nil, root.password == nil,
              root.query == nil, root.fragment == nil else { throw NetworkProblem.address }
        let old = allLocations.first { $0.root == root }
        guard old?.hidden != true else { throw NetworkProblem.permission }
        let id = old?.id ?? UUID()
        let saveLogin = remember && !user.isEmpty
        let share = SharedFolder(id: id, root: root, label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                                 encrypted: encrypted, needsLogin: !user.isEmpty, remembered: saveLogin, cacheID: UUID())
        if saveLogin {
            let login = ShareLogin(root: root, user: user, password: password, encrypted: encrypted)
            try ShareKeychain.replace(login, id: id)
        } else if old?.remembered == true {
            try ShareKeychain.remove(id)
        }
        do {
            try write(allLocations.filter { $0.id != id } + [share])
        } catch {
            if old == nil && saveLogin { try? ShareKeychain.remove(id) }
            throw error
        }
        return share
    }

    func remove(_ share: SharedFolder) {
        do {
            if share.remembered { try ShareKeychain.remove(share.id) }
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let url = URL(fileURLWithPath: share.database.path + suffix)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
            try write(allLocations.filter { $0.id != share.id })
            WatchHistory.shared.remove(share: share.id)
            Task { await FolderCache.shared.remove(share.id) }
            Task { await Stills.shared.clear(root: share.root) }
        } catch { self.error = "Unable to remove this library. Close its player and retry." }
    }
    var items: [SharedFolder] { allLocations.filter { $0.hidden != true } }

    func setHidden(_ hidden: Bool, id: UUID) {
        var next = allLocations
        guard let i = next.firstIndex(where: { $0.id == id }) else { return }
        next[i].hidden = hidden
        do { try write(next) }
        catch { self.error = "Unable to change visibility." }
    }

}

extension ShareKeychain {
    static func replace(_ login: ShareLogin, id: UUID) throws {
        let fields = [kSecValueData as String: try JSONEncoder().encode(login)]
        let status = SecItemUpdate(query(id) as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound { try store(login, id: id) }
        else if status != errSecSuccess { throw ShareError.keychain }
    }
}
