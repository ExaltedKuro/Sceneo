import XCTest
@testable import SceneoCore

final class CoreTests: XCTestCase {
    func testPreviewMontage() {
        XCTAssertEqual(PreviewSegment.montage(duration: 60).map(\.start), [6, 25, 44])
        XCTAssertEqual(PreviewSegment.montage(duration: 300).map(\.start), [30, 145, 260])
        XCTAssertEqual(PreviewSegment.montage(duration: 7200).map(\.start), [120, 3595, 7070])
        for length in [3.0, 6, 12, 29, 30, 37.5, 59, 61, 120, 600, 1199, 1200, 5400] {
            let clips = PreviewSegment.montage(duration: length)
            XCTAssertEqual(clips.count, 3)
            XCTAssertLessThanOrEqual(clips[0].length, 10)
            XCTAssertEqual(clips[0].start, length - clips[2].start - clips[2].length, accuracy: 0.001)
            for (a,b) in zip(clips, clips.dropFirst()) {
                XCTAssertLessThanOrEqual(a.start + a.length, b.start + 0.001)
            }
        }
        XCTAssertEqual(PreviewSegment.montage(duration: 2).count, 1)
        XCTAssertTrue(PreviewSegment.montage(duration: .nan).isEmpty)
        XCTAssertTrue(PreviewSegment.montage(duration: 0).isEmpty)
    }
    func testPlayerAndFolderGestures() {
        XCTAssertTrue(PlaybackPolicy.queueSwipe(dx: 12, dy: -90))
        XCTAssertFalse(PlaybackPolicy.queueSwipe(dx: 90, dy: -60))
        XCTAssertFalse(PlaybackPolicy.queueSwipe(dx: 0, dy: 100))
        XCTAssertTrue(PlaybackPolicy.dismissSwipe(start: 620, width: 800, dx: 20, dy: 130))
        XCTAssertFalse(PlaybackPolicy.dismissSwipe(start: 200, width: 800, dx: 0, dy: 220))
        XCTAssertFalse(PlaybackPolicy.dismissSwipe(start: 620, width: 800, dx: 5, dy: -150))
        XCTAssertFalse(PlaybackPolicy.dismissSwipe(start: 620, width: 800, dx: 110, dy: 120))
        XCTAssertTrue(PlaybackPolicy.backSwipe(start: 75, width: 390, dx: 110, dy: 25))
        XCTAssertFalse(PlaybackPolicy.backSwipe(start: 370, width: 390, dx: 110, dy: 5))
        XCTAssertFalse(PlaybackPolicy.backSwipe(start: 50, width: 390, dx: 100, dy: 145))
    }

    func testInteractiveSeekWindows() {
        XCTAssertEqual(PlaybackPolicy.seekWindow(target: 0, duration: 120, skip: true, network: true), 0)
        XCTAssertEqual(PlaybackPolicy.seekWindow(target: 120, duration: 120, skip: true, network: true), 0)
        XCTAssertEqual(PlaybackPolicy.seekWindow(target: 119.95, duration: 120, skip: true, network: true), 0.05, accuracy: 0.001)
        XCTAssertLessThan(PlaybackPolicy.seekWindow(target: 30, duration: 120, skip: false, network: true),
                          PlaybackPolicy.seekWindow(target: 30, duration: 120, skip: true, network: true))
    }

    func testDoubleTapZones() {
        XCTAssertEqual(PlaybackPolicy.tapOffset(fraction: 0.12, interval: 15), -15)
        XCTAssertEqual(PlaybackPolicy.tapOffset(fraction: 0.5, interval: 15), 0)
        XCTAssertEqual(PlaybackPolicy.tapOffset(fraction: 0.9, interval: 15), 15)
    }

    func testIndexWave() {
        XCTAssertEqual(GridPosition.wave(0), 1)
        XCTAssertGreaterThan(GridPosition.wave(1), GridPosition.wave(2))
        XCTAssertGreaterThan(GridPosition.wave(2), GridPosition.wave(3))
        XCTAssertEqual(GridPosition.wave(0.5), GridPosition.wave(-0.5))
        XCTAssertEqual(GridPosition.wave(4), 0, accuracy: 0.0001)
    }

    func testIndexFollowsVisibleRows() {
        func tile(_ y: Int) -> CGRect { CGRect(x: 0, y: y, width: 120, height: 200) }
        XCTAssertEqual(GridPosition.current([0: tile(14), 3: tile(232)], height: 600, count: 30), 0)
        XCTAssertEqual(GridPosition.current([0: tile(-180), 3: tile(38), 4: tile(38)], height: 600, count: 30), 3)
        XCTAssertEqual(GridPosition.current([21: tile(-52), 29: tile(386)], height: 600, count: 30), 29)
        XCTAssertNil(GridPosition.current([0: tile(0)], height: 600, count: 0))
    }

    func testRapidSkipsUsePendingPosition() {
        let first = PlaybackPolicy.jump(current: 10, pending: nil, by: 15, duration: 60)
        let second = PlaybackPolicy.jump(current: 10.1, pending: first, by: 15, duration: 60)
        XCTAssertEqual(second, 40)
        XCTAssertEqual(PlaybackPolicy.jump(current: .nan, pending: second, by: -15, duration: 60), 25)
        XCTAssertEqual(PlaybackPolicy.jump(current: 1, pending: nil, by: -15, duration: 60), 0)
        XCTAssertEqual(PlaybackPolicy.jump(current: 50, pending: nil, by: 15, duration: 60), 60)
        XCTAssertNil(PlaybackPolicy.jump(current: .nan, pending: nil, by: 15, duration: 60))
    }

    func testVideoTiming() {
        let paused = VideoTiming(duration: 7200, position: 2700)
        XCTAssertEqual(paused.buttonDetail, "1 hr 15 min left")
        XCTAssertEqual(paused.fraction, 0.375)
        XCTAssertEqual(VideoTiming(duration: 7200, position: 0).buttonDetail, "2 hr")
        XCTAssertEqual(VideoTiming(duration: 12, position: 4.2).buttonDetail, "8 sec left")
        XCTAssertEqual(VideoTiming(duration: 600, position: 600).position, 0)
        XCTAssertEqual(VideoTiming(duration: .nan, position: 65).buttonDetail, "at 1 min 5 sec")
        XCTAssertNil(VideoTiming(duration: nil, position: 0).buttonDetail)
    }

    func testPlaybackBounds() {
        XCTAssertEqual(PlaybackPolicy.resume(7.5, duration: 10), 7.5)
        for value in [Double.nan, .infinity, -1, 10, 100] {
            XCTAssertEqual(PlaybackPolicy.resume(value, duration: 10), 0)
        }
        XCTAssertEqual(PlaybackPolicy.target(-10, duration: 10), 0)
        XCTAssertEqual(PlaybackPolicy.target(12, duration: 10), 10)
        XCTAssertNil(PlaybackPolicy.target(.nan, duration: 10))
        XCTAssertNil(PlaybackPolicy.target(3, duration: .infinity))
    }

    func testPreferredAudio() {
        let tags = ["en-GB", "es-MX", "en-US", ""]
        XCTAssertEqual(PlaybackPolicy.match("EN_us", in: tags), 2)
        XCTAssertEqual(PlaybackPolicy.match("es", in: tags), 1)
        XCTAssertEqual(PlaybackPolicy.match("en-AU", in: tags), 0)
        XCTAssertNil(PlaybackPolicy.match("", in: tags))
        XCTAssertNil(PlaybackPolicy.match("fr", in: tags))
    }

    func testOrganization() throws {
        let db = try Catalog(path: ":memory:")
        try db.add(id: "a", title: "Movie")
        try db.save(23, id: "a", session: .playback)
        try db.queue("a")
        try db.organize("a", collection: "Movies", tags: "classic")
        try db.bookmark("a", at: 23, title: "Second")
        try db.bookmark("a", at: 10, title: "First")
        try db.watched(true, id: "a")
        let movie = try XCTUnwrap(db.list().first)
        XCTAssertTrue(movie.watched && movie.queued)
        XCTAssertEqual(movie.position, 0)
        XCTAssertEqual(movie.tags, "classic")
        let marks = try db.bookmarks("a")
        XCTAssertEqual(marks.map(\.seconds), [10, 23])
        try db.removeBookmark(try XCTUnwrap(marks.first).id, movie: "a")
        XCTAssertEqual(try db.bookmarks("a").first?.title, "Second")
        XCTAssertThrowsError(try db.bookmark("a", at: .nan, title: "Bad"))
    }

    func testRemoval() throws {
        let db = try Catalog(path: ":memory:")
        let id = UUID().uuidString + ".mov"
        let folder = FileManager.default.temporaryDirectory
        XCTAssertEqual(Catalog.importedURL(id, in: folder)?.lastPathComponent, id)
        for invalid in ["../source.mov", "library.sqlite", id + "/other", id + ".bak", id + "%2F"] {
            XCTAssertNil(Catalog.importedURL(invalid, in: folder))
        }
        try db.add(id: id, title: "Copy")
        try db.bookmark(id, at: 5, title: "Test")
        try db.removeCopy(id)
        XCTAssertTrue(try db.bookmarks(id).isEmpty)
        XCTAssertEqual(try db.pendingRemovals(), [id])
        try db.acknowledgeRemoval(id)
        XCTAssertTrue(try db.pendingRemovals().isEmpty)
    }

    func testProfiles() {
        XCTAssertEqual(AnalysisProfile.automatic.mode(for: "Sports Highlights"), 1)
        XCTAssertEqual(AnalysisProfile.automatic.mode(for: "My_Tutorial"), 2)
        XCTAssertEqual(AnalysisProfile.balanced.mode(for: "Sports"), 0)
        XCTAssertEqual(AnalysisProfile.motion.mode(for: "Lecture"), 1)
    }

    func testBoundaries() throws {
        for duration in [Double.nan, .infinity, 0, -1] {
            XCTAssertTrue(PreviewSegment.candidates(duration: duration).isEmpty)
        }
        XCTAssertEqual(PreviewSegment.candidates(duration: 4), [PreviewSegment(start: 0, length: 4)])
        for duration in [20.0, 20.1, 80, 7200] {
            let options = PreviewSegment.candidates(duration: duration)
            XCTAssertLessThanOrEqual(options.count, 8)
            XCTAssertEqual(options.first?.start, 0)
            XCTAssertEqual(options.last?.start, duration - 20)
            XCTAssertTrue(options.allSatisfy { $0.start >= 0 && $0.length == 20 && $0.start + $0.length <= duration })
        }
    }

    func testRanking() throws {
        XCTAssertNil(PreviewSegment.score([[0,0], [0,0]]))
        XCTAssertNil(PreviewSegment.score([[1], [2,3]]))
        let still = try XCTUnwrap(PreviewSegment.score([[10,200], [10,200]]))
        let moving = try XCTUnwrap(PreviewSegment.score([[10,200], [35,225]]))
        XCTAssertGreaterThan(moving, still)
    }

    func testResumeIsolation() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: path) }
        do {
            let catalog = try Catalog(path: path)
            try catalog.add(id: "a", title: "A's film")
            try catalog.toggle("a")
            try catalog.save(70, id: "a", session: .playback)
            try catalog.save(12, id: "a", session: .preview)
            try catalog.cache(PreviewSegment(start: 5, length: 20), id: "a", version: 1)
            XCTAssertThrowsError(try catalog.save(.nan, id: "a", session: .playback))
        }
        let catalog = try Catalog(path: path)
        let movie = try XCTUnwrap(catalog.list().first)
        XCTAssertEqual(try catalog.cached(id: "a", version: 1)?.start, 5)
        XCTAssertNil(try catalog.cached(id: "a", version: 2))
        XCTAssertEqual(movie.position, 70)
        XCTAssertTrue(movie.favorite)
        XCTAssertEqual(movie.title, "A's film")
    }
}
