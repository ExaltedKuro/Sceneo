#if SWIFT_PACKAGE
import SceneoSignal
#endif
import Foundation

struct PreviewSegment: Equatable {
    let start: Double
    let length: Double

    static func montage(duration: Double) -> [PreviewSegment] {
        guard duration.isFinite, duration > 0 else { return [] }
        if duration < 3 { return [PreviewSegment(start: 0, length: duration)] }
        // Leave 10% at each edge for short clips, 30s at five minutes
        // and two minutes at twenty minutes and beyond.
        let margin = min(120, duration * 0.10)
        let length = min(10, (duration - 2 * margin) / 3)
        return [margin, (duration - length) / 2, duration - margin - length].map {
            PreviewSegment(start: $0, length: length)
        }
    }

    static func candidates(duration: Double, limit: Double = 20) -> [PreviewSegment] {
        guard duration.isFinite, duration > 0, limit.isFinite, limit > 0 else { return [] }
        let length = min(limit, duration)
        let span = duration - length
        if span == 0 { return [PreviewSegment(start: 0, length: length)] }
        let steps = Int(min(7, ceil(span / length)))
        return (0...steps).map { PreviewSegment(start: span * (Double($0) / Double(steps)), length: length) }
    }

    static func score(_ frames: [[UInt8]], mode: Int = 0) -> Double? {
        guard let size = frames.first?.count, (2...262144).contains(size),
              (2...64).contains(frames.count), frames.allSatisfy({ $0.count == size }) else { return nil }
        let width = size == 576 ? 32 : size
        let pixels = frames.flatMap { $0 }
        let value = pixels.withUnsafeBufferPointer {
            sceneo_score($0.baseAddress, $0.count, Int32(width), Int32(size / width), Int32(clamping: mode))
        }
        return value >= 0 ? value : nil
    }
}

enum AnalysisProfile: String, CaseIterable {
    case automatic = "Automatic", balanced = "Balanced", motion = "Motion", detail = "Detail"

    func mode(for title: String) -> Int {
        switch self {
        case .motion: return 1
        case .detail: return 2
        case .balanced: return 0
        case .automatic:
            let words = Set(title.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted))
            if !words.isDisjoint(with: ["gameplay", "sports", "racing", "football"]) { return 1 }
            if !words.isDisjoint(with: ["tutorial", "lecture", "documentary"]) { return 2 }
            return 0
        }
    }
}
