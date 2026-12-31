import Foundation

enum PlaybackPolicy {
    static func tapOffset(fraction: Double, interval: Int) -> Int {
        if fraction < 1.0 / 3.0 { return -interval }
        if fraction > 2.0 / 3.0 { return interval }
        return 0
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
        let visible = frames.filter { $0.value.maxY > 0 && $0.value.minY < height && (0..<count).contains($0.key) }
        let last = count - 1
        if (visible[last]?.maxY ?? .infinity) <= height - 10 && (visible[0]?.minY ?? -1) < 0 { return last }
        return visible.filter { $0.value.maxY > min($0.value.height * 0.45, height * 0.25) }.keys.min() ?? visible.keys.min()
    }
}
