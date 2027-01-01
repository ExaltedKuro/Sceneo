import Foundation
import CryptoKit
import SwiftUI

actor FolderCache {
    static let shared = FolderCache()
    static let base = URL.cachesDirectory.appending(path: "SceneoFolders")
    struct Position: Codable {
        let id: String
        let anchor: Double
    }
    struct Row: Codable {
        let name: String
        let folder: Bool
        let revision: String
    }
    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func file(_ share: SharedFolder, _ folder: URL) -> URL {
        Self.base.appending(path: share.id.uuidString)
            .appending(path: Self.digest((share.cacheID ?? share.id).uuidString + folder.absoluteString) + ".json")
    }
    func save(_ rows: [NetworkEntry], in folder: URL, share: SharedFolder) {
        guard share.remembered || !share.needsLogin, !Task.isCancelled else { return }
        let stored = rows.map { Row(name: $0.name, folder: $0.folder, revision: $0.revision) }
        write(stored, to: file(share, folder))
    }
    func load(_ folder: URL, share: SharedFolder) -> [NetworkEntry]? {
        guard share.remembered || !share.needsLogin, !Task.isCancelled,
              let data = try? Data(contentsOf: file(share, folder)),
              let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return rows.compactMap {
            guard !["", ".", ".."].contains($0.name), !$0.name.contains("/"), !$0.name.contains("\\") else { return nil }
            return NetworkEntry(url: folder.appendingPathComponent($0.name, isDirectory: $0.folder),
                                folder: $0.folder, revision: $0.revision)
        }
    }
    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: Self.base.appending(path: id.uuidString))
    }
    private func write<T: Encodable>(_ value: T, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
        } catch { /* A cache miss always falls back to the server. */ }
    }

    private func positionFile(_ key: String) -> URL {
        Self.base.appending(path: "Positions").appending(path: Self.digest(key))
    }
    func position(_ key: String) -> Position? {
        guard let data = try? Data(contentsOf: positionFile(key)) else { return nil }
        return try? JSONDecoder().decode(Position.self, from: data)
    }
    func remember(_ key: String, id: String, anchor: CGFloat) {
        write(Position(id: Self.digest(id), anchor: Double(anchor)), to: positionFile(key))
    }
    func find(_ digest: String, in ids: [String]) -> Int? {
        ids.firstIndex { !Task.isCancelled && Self.digest($0) == digest }
    }
}

// Sort lightweight descriptors off the UI thread. Changes to thumbnail, progress
// and playback state keep the same ordering and do not re-run the sort.
struct GridLabel: Equatable {
    let title: String
    let folder: Bool
}
struct GridOrder {
    struct Row {
        let index: Int
        let title: String
        let letter: String
    }
    var rows: [Row] = []
    var letters: [String] = []
    var offsets: [String: Int] = [:]
    static func make(_ labels: [GridLabel]) async -> GridOrder {
        var result = GridOrder()
        var rows = [Row]()
        rows.reserveCapacity(labels.count)
        for (i, label) in labels.enumerated() {
            if Task.isCancelled { return GridOrder() }
            let name = label.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let first = String(name.prefix(1)).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current).uppercased()
            let key = first.first.map { $0.isLetter ? String($0) : "#" } ?? "#"
            rows.append(Row(index: i, title: name, letter: label.folder ? "⌑" : key))
        }
        rows.sort {
            if $0.letter != $1.letter {
                if $0.letter == "⌑" { return true }
                if $1.letter == "⌑" { return false }
                return $0.letter < $1.letter
            }
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.index < $1.index : order == .orderedAscending
        }
        for (i, row) in rows.enumerated() where result.offsets[row.letter] == nil {
            result.offsets[row.letter] = i
            result.letters.append(row.letter)
        }
        result.rows = rows
        return result
    }
}

struct TitleGrid<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    let labels: [GridLabel]
    let motion: FolderMotion?
    let location: String?
    let preload: (([Item]) async -> Void)?
    let tile: (Item) -> Tile
    @State private var order = GridOrder()
    @State private var applied = [GridLabel]()

    init(_ items: [Item], title: (Item) -> String, folder: (Item) -> Bool = { _ in false },
         motion: FolderMotion? = nil, location: String? = nil, preload: (([Item]) async -> Void)? = nil,
         @ViewBuilder tile: @escaping (Item) -> Tile) {
        self.items = items
        labels = items.map { GridLabel(title: title($0), folder: folder($0)) }
        self.motion = motion
        self.location = location
        self.preload = preload
        self.tile = tile
    }

    var body: some View {
        Group {
            if applied == labels {
                OrderedGrid(items: items, order: order, tile: tile, motion: motion, location: location, preload: preload)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task(id: labels) {
            guard applied != labels else { return }
            let sorted = await GridOrder.make(labels)
            guard !Task.isCancelled else { return }
            order = sorted
            applied = labels
        }
    }
}
