import Foundation

struct SubtitleFile: Sendable {
    let name: String
    let text: String
    var delay = 0.0
    var enabled = true
    static let limit = 4 * 1024 * 1024
    static let extensions = ["srt", "vtt", "ass", "ssa"]

    enum Problem: LocalizedError {
        case size, encoding, format, empty
        var errorDescription: String? {
            switch self {
            case .size: return "Choose a subtitle file up to 4 MB."
            case .encoding: return "Save the subtitles as UTF-8 or UTF-16 with a byte order mark."
            case .format: return "Choose an SRT, VTT, ASS or SSA subtitle file."
            case .empty: return "No readable timed subtitles were found."
            }
        }
    }

    static func read(_ url: URL) throws -> SubtitleFile {
        guard extensions.contains(url.pathExtension.lowercased()) else { throw Problem.format }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw Problem.size }
        let wide = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
        guard let value = String(data: bytes, encoding: wide ? .utf16 : .utf8),
              !value.contains("\0") else { throw Problem.encoding }
        return SubtitleFile(name: url.lastPathComponent, text: value)
    }
}

struct SubtitleTimeline: Sendable {
    struct Cue: Identifiable, Sendable {
        let id: Int
        let start: Double
        let end: Double
        let text: String
    }
    let cues: [Cue]
    private let latestEnd: [Double]

    init(_ file: SubtitleFile) throws {
        let source = file.text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
        let ext = (file.name as NSString).pathExtension.lowercased()
        guard SubtitleFile.extensions.contains(ext) else { throw SubtitleFile.Problem.format }
        var result = [Cue]()
        func append(_ from: String, _ to: String, _ body: String, ass: Bool = false) {
            guard let start = Self.timestamp(from), let end = Self.timestamp(to), end > start,
                  body.utf8.count < 16384 else { return }
            var value = body
            if ass {
                value = value.replacingOccurrences(of: #"\{[^{}]*\}"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\h", with: " ")
            } else {
                value = value.replacingOccurrences(of: #"<[^<>\n]+>"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result.append(Cue(id: result.count, start: start, end: end, text: value)) }
        }
        if ext == "ass" || ext == "ssa" {
            var events = false
            var fields = ["layer","start","end","style","name","marginl","marginr","marginv","effect","text"]
            for line in source.components(separatedBy: "\n") {
                let row = line.trimmingCharacters(in: .whitespaces)
                if row.hasPrefix("[") { events = row.lowercased() == "[events]" }
                guard events else { continue }
                if row.lowercased().hasPrefix("format:") {
                    fields = row.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                } else if row.lowercased().hasPrefix("dialogue:"), fields.last == "text",
                          let a = fields.firstIndex(of: "start"), let b = fields.firstIndex(of: "end") {
                    let parts = row.dropFirst(9).split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false)
                    guard parts.count == fields.count, let text = parts.last else { continue }
                    append(String(parts[a]), String(parts[b]), String(text), ass: true)
                }
            }
        } else {
            var block = [String]()
            func flush() {
                defer { block.removeAll(keepingCapacity: true) }
                guard let first = block.first, first != "NOTE", !first.hasPrefix("NOTE "),
                      !["WEBVTT","STYLE","REGION"].contains(first),
                      let index = block.prefix(2).firstIndex(where: { $0.contains("-->") }) else { return }
                let times = block[index].components(separatedBy: "-->")
                guard times.count == 2, let end = times[1].split(whereSeparator: { $0.isWhitespace }).first else { return }
                append(times[0], String(end), block.dropFirst(index + 1).joined(separator: "\n"))
            }
            for line in source.components(separatedBy: "\n") {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
                else { block.append(line) }
            }
            flush()
        }
        guard !result.isEmpty else { throw SubtitleFile.Problem.empty }
        cues = result.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        var end = 0.0
        latestEnd = cues.map { end = max(end, $0.end); return end }
    }

    private static func timestamp(_ value: String) -> Double? {
        let time = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let fields = time.components(separatedBy: ":")
        guard fields.count == 2 || fields.count == 3,
              let hours = Int(fields.count == 3 ? fields[0] : "0"), (0...999).contains(hours),
              let minutes = Int(fields[fields.count-2]), (0..<60).contains(minutes),
              let last = fields.last, last.allSatisfy({ $0.isNumber || $0 == "." }),
              let seconds = Double(last), (0..<60).contains(seconds) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    func text(at time: Double, delay: Double = 0) -> String {
        let point = time - delay
        guard point.isFinite else { return "" }
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if latestEnd[mid] <= point { low = mid + 1 } else { high = mid }
        }
        var lines = [String]()
        for cue in cues.dropFirst(low) {
            if cue.start > point { break }
            if point < cue.end { lines.append(cue.text) }
        }
        return lines.joined(separator: "\n")
    }
}
