#if SCENEO_SMOKE && targetEnvironment(simulator)
import Foundation
import AVFoundation

@MainActor enum NetworkCheck {
    static func run() async -> String {
        guard let password = ProcessInfo.processInfo.environment["SCENEO_FIXTURE_PASSWORD"],
              !password.isEmpty else { return "LOCAL ONLY" }
        guard let fixture = Bundle.main.url(forResource: "playback", withExtension: "mp4"),
              let reference = try? Data(contentsOf: fixture) else { return "Missing network fixture" }
        let http = "http://127.0.0.1:18781"
        let https = "https://127.0.0.1:18782"
        var stage = "range rejection"
        do {
            for path in ["ignore", "redirect"] {
                let test = try NetworkConnection(address: http + "/" + path, kind: .direct, allowHTTP: true)
                do {
                    _ = try await test.open(test.root)
                    return "Accepted invalid server response"
                } catch NetworkProblem.unsupported where path == "ignore" {
                } catch NetworkProblem.redirect where path == "redirect" {
                }
            }
            stage = "WebDAV credentials"
            let denied = try NetworkConnection(address: https + "/dav/", kind: .dav)
            do {
                _ = try await denied.list(denied.root)
                return "WebDAV allowed anonymous access"
            } catch NetworkProblem.permission {}
            var errors = [String]()
            var verified = [String]()
            for (name, kind, address) in [
                ("HTTP", SourceKind.direct, http + "/movie.mp4"),
                ("HTTPS", .direct, https + "/movie.mp4"),
                ("WebDAV", .dav, https + "/dav/"),
                ("SMB", .smb, "smb://127.0.0.1:18783/videos/")
            ] {
                do {
                    stage = name + " connect"
                    let auth = kind != .direct
                    let server = try NetworkConnection(address: address, kind: kind, user: auth ? "viewer" : "",
                        password: auth ? password : "", allowHTTP: true)
                    try await server.connect()
                    var url = server.root
                    if kind != .direct {
                        stage = name + " list"
                        let rows = try await server.list(server.root)
                        guard rows.count == 1, let row = rows.first, !row.folder else {
                            errors.append(stage + " returned \(rows.count) entries")
                            continue
                        }
                        url = row.url
                    }
                    stage = name + " stat"
                    let stream = try await server.open(url)
                    stage = name + " random byte reads"
                    guard stream.length == Int64(reference.count),
                          try await stream.read(130..<259) == reference.subdata(in: 130..<259),
                          try await stream.read((stream.length - 32)..<stream.length) == reference.suffix(32)
                    else { errors.append(stage); continue }
                    stage = name + " playback"
                    let memory = Library(memory: true)
                    let movie = try memory.networkMovie(id: UUID().uuidString, title: stream.title)
                    let player = FullPlayback()
                    defer { player.close() }
                    await player.open(movie, url: stream.playbackURL, library: memory, language: "en", stream: stream)
                    guard player.ready, let item = player.player.currentItem else {
                        errors.append(stage + " " + (player.failure ?? "not ready"))
                        continue
                    }
                    stage = name + " seek"
                    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
                    item.add(output)
                    defer { item.remove(output) }
                    guard item.status == .readyToPlay else { errors.append(stage + " premature readiness"); continue }
                    guard await player.seek(6) else {
                        errors.append(stage + " status=\(item.status.rawValue) duration=\(item.duration.seconds)")
                        continue
                    }
                    player.player.play()
                    var decoded = false
                    for _ in 0..<80 {
                        try await Task.sleep(for: .milliseconds(100))
                        let now = player.player.currentTime()
                        if now.seconds > 6.1, output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil {
                            decoded = true
                            break
                        }
                    }
                    guard decoded else { errors.append(name + " decode"); continue }
                    player.pauseForDisconnect()
                    guard let checkpoint = memory.movies.first?.position, checkpoint >= 6 else {
                        errors.append(name + " network progress")
                        continue
                    }
                    verified.append(name)
                } catch {
                    let problem = error as NSError
                    errors.append("\(stage) \(problem.domain) \(problem.code)")
                }
            }
            return errors.isEmpty ? "PASS " + verified.joined(separator: " ") : errors.joined(separator: " / ")
        } catch {
            let problem = error as NSError
            return "\(stage) \(problem.domain) \(problem.code)"
        }
    }
}
#endif
