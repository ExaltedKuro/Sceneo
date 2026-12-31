import Foundation

enum PlaybackPolicy {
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
