import Foundation
import CoreGraphics

enum PlaybackPolicy {
    static func tapOffset(fraction: Double, interval: Int) -> Int {
        if fraction < 1.0 / 3.0 { return -interval }
        if fraction > 2.0 / 3.0 { return interval }
        return 0
    }

    static func jump(current: Double, pending: Double?, by delta: Double, duration: Double) -> Double? {
        target((pending ?? current) + delta, duration: duration)
    }

    static func resume(_ saved: Double, duration: Double) -> Double {
        guard saved.isFinite, saved > 0, duration.isFinite, saved < duration else { return 0 }
        return saved
    }

    static func target(_ seconds: Double, duration: Double) -> Double? {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(max(0, seconds), duration)
    }

    static func match(_ preferred: String, in languages: [String]) -> Int? {
        func canonical(_ tag: String) -> String {
            tag.lowercased().replacingOccurrences(of: "_", with: "-")
        }
        let wanted = canonical(preferred)
        guard let base = wanted.split(separator: "-").first else { return nil }
        let tags = languages.map(canonical)
        return tags.firstIndex(of: wanted) ?? tags.firstIndex { $0.split(separator: "-").first == base }
    }
}

enum GridPosition {
    static func current(_ frames: [Int: CGRect], height: CGFloat, count: Int) -> Int? {
        guard height > 0, count > 0 else { return nil }
        var top = count
        var partial = count
        for (i, frame) in frames {
            guard i >= 0, i < count, frame.maxY > 0, frame.minY < height else { continue }
            if i == count - 1, frame.maxY <= height - 10, (frames[0]?.minY ?? -1) < 0 { return i }
            partial = Swift.min(partial, i)
            let threshold = Swift.min(frame.size.height * 0.45, height * 0.25)
            if frame.maxY > threshold { top = Swift.min(top, i) }
        }
        if top < count { return top }
        return partial < count ? partial : nil
    }
}
