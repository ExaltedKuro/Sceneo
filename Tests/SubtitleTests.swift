import XCTest
@testable import SceneoCore

final class SubtitleTests: XCTestCase {
    func testSRTOverlapAndOffset() throws {
        let raw = "\u{feff}2\r\n00:00:02,000 --> 00:00:03,000\r\nShort\r\n\r\n1\r\n00:00:01,000 --> 00:00:06,000\r\n<i>Hello</i>\r\nWorld"
        let track = try SubtitleTimeline(SubtitleFile(name: "test.SRT", text: raw))
        XCTAssertEqual(track.text(at: 1), "Hello\nWorld")
        XCTAssertEqual(track.text(at: 2), "Hello\nWorld\nShort")
        XCTAssertEqual(track.text(at: 3), "Hello\nWorld")
        XCTAssertEqual(track.text(at: 6), "")
        XCTAssertEqual(track.text(at: 1, delay: 0.5), "")
        XCTAssertEqual(track.text(at: 0, delay: -2), "Hello\nWorld\nShort")
        XCTAssertEqual(track.text(at: .nan), "")
    }

    func testWebVTTSettingsAndNotes() throws {
        let text = """
        WEBVTT

        NOTE hidden
        00:00.000 --> 00:01.000
        Ignore me

        sample
        00:01.250 --> 00:05.000 align:start
        <v Narrator>Amélie &amp; 李
        """
        let track = try SubtitleTimeline(SubtitleFile(name: "sample.vtt", text: text))
        XCTAssertEqual(track.cues.count, 1)
        XCTAssertEqual(track.text(at: 1.25), "Amélie & 李")
    }

    func testDialogue() throws {
        let lines = """
        [Events]
        Format: Layer, Start, End, Style, Text
        Comment: 0,0:00:01.00,0:00:04.00,Default,Ignore me
        Dialogue: 0,0:00:01.00,0:00:04.00,Default,{\\i1}One, two\\Nthree
        """
        for ext in ["ass","ssa"] {
            let track = try SubtitleTimeline(SubtitleFile(name: "sub." + ext, text: lines))
            XCTAssertEqual(track.text(at: 2), "One, two\nthree")
        }
    }

    func testInvalidAndUnsupportedFiles() {
        for line in ["00:90:01,000 --> 00:99:02,000", "00:02.000 --> 00:01.000", "bad"] {
            XCTAssertThrowsError(try SubtitleTimeline(SubtitleFile(name: "x.vtt", text: line + "\nText")))
        }
        XCTAssertThrowsError(try SubtitleTimeline(SubtitleFile(name: "scan.sup", text: "00:01.000 --> 00:03.000\nText")))
    }

    func testAttachment() throws {
        let db = try Catalog(path: ":memory:")
        try db.add(id: "a", title: "Fixture")
        try db.attach(SubtitleFile(name: "sub.srt", text: "1\n00:00:01,000 --> 00:00:03,000\nText"), to: "a")
        try db.adjustSubtitle("a", delay: -0.25, enabled: false)
        let file = try XCTUnwrap(db.subtitle("a"))
        XCTAssertEqual(file.delay, -0.25)
        XCTAssertFalse(file.enabled)
        XCTAssertEqual(try SubtitleTimeline(file).text(at: 0.8, delay: file.delay), "Text")
        try db.removeCopy("a")
        XCTAssertNil(try db.subtitle("a"))
    }
}
