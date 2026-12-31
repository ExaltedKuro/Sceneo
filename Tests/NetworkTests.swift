import XCTest
@testable import SceneoCore

final class NetworkTests: XCTestCase {
    func testAddressPolicy() throws {
        func endpoint(_ value: String, credentials: Bool = false) throws -> URL {
            try NetworkPolicy.endpoint(value, kind: .direct, allowHTTP: true, hasCredentials: credentials)
        }
        XCTAssertEqual(try endpoint("https://example.org/test.mp4?token=sample").scheme, "https")
        XCTAssertEqual(try endpoint("http://192.168.2.10/movie").host, "192.168.2.10")
        for invalid in ["file:///tmp/movie", "https://user:secret@example.org/x", "http://example.org",
                        "http://192.168.1.1.example.org/", "http://localhost/a?secret=x", "https://example.org/%2e%2e/x"] {
            XCTAssertThrowsError(try endpoint(invalid))
        }
        XCTAssertThrowsError(try endpoint("http://localhost/x", credentials: true))
        XCTAssertThrowsError(try NetworkPolicy.endpoint("http://localhost", kind: .dav, allowHTTP: false, hasCredentials: false))
        XCTAssertThrowsError(try NetworkPolicy.endpoint("smb://host/", kind: .smb, allowHTTP: false, hasCredentials: false))
        let smb = try NetworkPolicy.endpoint("smb://nas/Movies", kind: .smb, allowHTTP: false, hasCredentials: true)
        XCTAssertEqual(smb.absoluteString, "smb://nas/Movies/")
    }

    func testRangeValidation() throws {
        XCTAssertEqual(try NetworkPolicy.total("bytes 5-14/2000", expected: 5..<15), 2000)
        for header in ["bytes 0-14/2000","bytes 5-14/3","bytes 5-14/*","bytes 5-14/2/300","bytes 5-15/2000"] {
            XCTAssertThrowsError(try NetworkPolicy.total(header, expected: 5..<15))
        }
    }

    func testWebDAVBoundaries() throws {
        let base = try XCTUnwrap(URL(string: "https://server.example/dav/"))
        let xml = """
        <D:multistatus xmlns:D="DAV:">
        <D:response><D:href>/dav/</D:href></D:response>
        <D:response><D:href>/dav/My%20video.mp4</D:href></D:response>
        <D:response><D:href>Series/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
        <D:response><D:href>https://elsewhere.example/dav/file</D:href></D:response>
        </D:multistatus>
        """
        let entries = try DAVListing(base: base).parse(Data(xml.utf8))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first(where: { !$0.folder })?.name, "My video.mp4")
        XCTAssertEqual(entries.first(where: { $0.folder })?.name, "Series")
        for href in ["../file","/dav/%2e%2e","//other.example/dav/x","/dav/nested/file","/dav/a%2Fb","/dav/a?token=secret"] {
            XCTAssertNil(NetworkPolicy.child(href, of: base, folder: false))
        }
        XCTAssertThrowsError(try DAVListing(base: base).parse(Data("<!DOCTYPE x><x/>".utf8)))
    }
}
