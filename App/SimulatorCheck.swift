#if SCENEO_SMOKE && targetEnvironment(simulator)
import AVFoundation
import Foundation

@MainActor enum SimulatorCheck {
    static func run(library: Library, preview: Preview) async {
        let report = URL.documentsDirectory.appending(path: "sceneo-result.txt")
        var stage = "fixture"
        defer { try? stage.write(to: report, atomically: true, encoding: .utf8) }
        guard let source = Bundle.main.url(forResource: "contrast", withExtension: "mp4"),
              let db = library.catalog else { return }
        let token = UUID()
        defer { preview.stop(token) }
        do {
            stage = "import"
            let original = try Data(contentsOf: source)
            let before = Set(library.movies.map(\.id))
            await library.add(source)
            guard let movie = library.movies.first(where: { !before.contains($0.id) }),
                  library.error == nil else { return }
            let url = library.url(movie)
            guard try Data(contentsOf: url) == original else { return }
            stage = "checkpoint"
            library.save(2, movie.id)
            guard library.movies.first(where: { $0.id == movie.id })?.position == 2 else { return }
            try db.bookmark(movie.id, at: 1, title: "Marker")
            for attempt in 1...2 {
                stage = "preview \(attempt) did not advance"
                preview.start(url, token: token, title: movie.title, catalog: db)
                for _ in 0..<300 {
                    if let player = preview.player, player.currentTime().seconds > 0.15 { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let player = preview.player, player.currentTime().seconds > 0.15 else {
                    stage += " / " + preview.message
                    return
                }
                stage = "mute reset or ownership"
                guard preview.muted, player.isMuted else { return }
                preview.toggleMute(UUID())
                guard player.isMuted else { return }
                preview.toggleMute(token)
                guard !player.isMuted else { return }
                preview.stop(token)
                guard preview.player == nil, preview.muted else { return }
            }
            stage = "resume isolation"
            guard try db.list().first(where: { $0.id == movie.id })?.position == 2,
                  try db.bookmarks(movie.id).count == 1 else { return }
            stage = "copy cleanup"
            library.remove(movie)
            guard library.error == nil, !FileManager.default.fileExists(atPath: url.path),
                  try db.pendingRemovals().isEmpty, try db.bookmarks(movie.id).isEmpty,
                  try Data(contentsOf: source) == original,
                  Set(library.movies.map(\.id)) == before else { return }
            stage = "PASS"
        } catch {
            stage += " / " + String(describing: error)
        }
    }
}
#endif
