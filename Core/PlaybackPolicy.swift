import Foundation
import CoreGraphics

enum PlaybackPolicy {
    static func queueSwipe(dx: CGFloat, dy: CGFloat) -> Bool {
        dy <= -58 && -dy > abs(dx) * 1.5
    }

    static func dismissSwipe(start: CGFloat, width: CGFloat, dx: CGFloat, dy: CGFloat) -> Bool {
        width > 0 && start >= width / 2 && dy >= 82 && dy > abs(dx) * 1.65
    }

    static func backSwipe(start: CGFloat, width: CGFloat, dx: CGFloat, dy: CGFloat) -> Bool {
        width > 0 && start < width - 36 && dx >= min(108, max(64, width * 0.18)) && dx > abs(dy) * 1.8
    }

    static func seekWindow(target: Double, duration: Double, skip: Bool, network: Bool) -> Double {
        guard target > 0, target < duration else { return 0 }
        return min(skip ? (network ? 0.35 : 0.2) : 0.10, target, duration - target)
    }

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
    static func wave(_ distance: Double) -> Double {
        let phase = min(1, abs(distance) / 3.25)
        return (1 + cos(.pi * phase)) / 2
    }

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

struct VideoTiming {
    let duration: Double?
    let position: Double

    init(duration: Double?, position: Double) {
        if let duration, duration.isFinite, duration > 0 {
            self.duration = duration
            self.position = PlaybackPolicy.resume(position, duration: duration)
        } else {
            self.duration = nil
            self.position = position.isFinite && position > 0 ? position : 0
        }
    }

    var fraction: Double? { duration.map { position / $0 } }
    var remaining: Double? { duration.map { $0 - position } }

    static func label(_ interval: Double) -> String {
        guard interval.isFinite, interval > 0, interval < Double(Int.max) else { return "0 sec" }
        let total = Int(ceil(interval))
        let hours = total / 3600, minutes = (total / 60) % 60, seconds = total % 60
        if hours > 0 { return "\(hours) hr" + (minutes == 0 ? "" : " \(minutes) min") }
        if minutes > 0 { return "\(minutes) min" + (seconds == 0 ? "" : " \(seconds) sec") }
        return "\(seconds) sec"
    }

    var buttonDetail: String? {
        if position > 0 {
            if let remaining { return Self.label(remaining) + " left" }
            return "at " + Self.label(position)
        }
        return duration.map(Self.label)
    }
}
