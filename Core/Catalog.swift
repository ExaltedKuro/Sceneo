import Foundation
import SQLite3

struct Movie: Identifiable {
    let id: String
    let title: String
    var position: Double
    let favorite: Bool
    let watched: Bool
    let queued: Bool
    let collection: String
    let tags: String
}

struct Bookmark: Identifiable {
    let id: String
    let seconds: Double
    let title: String
}

enum Session { case preview, playback }

final class Catalog {
    enum Failure: Error { case database, invalidPosition }
    private let db: OpaquePointer
    private static let schema = """
    BEGIN IMMEDIATE;
    CREATE TABLE IF NOT EXISTS movies(
        id TEXT PRIMARY KEY NOT NULL,
        title TEXT NOT NULL,
        position REAL NOT NULL DEFAULT 0 CHECK(position >= 0),
        favorite INTEGER NOT NULL DEFAULT 0 CHECK(favorite IN (0,1))
    );
    CREATE TABLE IF NOT EXISTS previews(
        movie TEXT PRIMARY KEY NOT NULL REFERENCES movies(id) ON DELETE CASCADE,
        version INTEGER NOT NULL,
        start REAL NOT NULL CHECK(start >= 0),
        length REAL NOT NULL CHECK(length > 0)
    );
    CREATE TABLE IF NOT EXISTS organization(
        movie TEXT PRIMARY KEY NOT NULL REFERENCES movies(id) ON DELETE CASCADE,
        watched INTEGER NOT NULL DEFAULT 0 CHECK(watched IN (0,1)),
        queued INTEGER NOT NULL DEFAULT 0 CHECK(queued IN (0,1)),
        collection TEXT NOT NULL DEFAULT '',
        tags TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS bookmarks(
        id TEXT PRIMARY KEY NOT NULL,
        movie TEXT NOT NULL REFERENCES movies(id) ON DELETE CASCADE,
        seconds REAL NOT NULL CHECK(seconds >= 0),
        title TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS bookmark_time ON bookmarks(movie,seconds);
    CREATE TRIGGER IF NOT EXISTS mark_complete AFTER UPDATE OF watched ON organization
    WHEN NEW.watched=1 BEGIN
        UPDATE movies SET position=0 WHERE id=NEW.movie;
    END;
    CREATE TRIGGER IF NOT EXISTS organize_movie AFTER INSERT ON movies BEGIN
        INSERT INTO organization(movie) VALUES(NEW.id);
    END;
    INSERT OR IGNORE INTO organization(movie) SELECT id FROM movies;
    CREATE TABLE IF NOT EXISTS pending_removals(id TEXT PRIMARY KEY NOT NULL);
    CREATE TRIGGER IF NOT EXISTS schedule_removal AFTER DELETE ON movies BEGIN
        INSERT OR IGNORE INTO pending_removals(id) VALUES(OLD.id);
    END;
    CREATE TABLE IF NOT EXISTS subtitles(
        movie TEXT PRIMARY KEY NOT NULL REFERENCES movies(id) ON DELETE CASCADE,
        name TEXT NOT NULL, body TEXT NOT NULL,
        delay REAL NOT NULL CHECK(delay BETWEEN -30 AND 30),
        enabled INTEGER NOT NULL CHECK(enabled IN (0,1))
    );
    PRAGMA user_version = 5;
    COMMIT;
    """

    init(path: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.database
        }
        db = handle
        try query("PRAGMA user_version") { row in
            guard sqlite3_column_int(row, 0) <= 5 else { throw Failure.database }
        }
        guard sqlite3_exec(db, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, Self.schema, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
    }
    deinit { sqlite3_close(db) }

    private func query(_ sql: String, _ values: [String] = [],
                       read: (OpaquePointer) throws -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(i + 1), value, -1,
                                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw Failure.database }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try read(statement)
            case SQLITE_DONE: return
            default: throw Failure.database
            }
        }
    }

    func add(id: String, title: String) throws {
        try query("INSERT INTO movies(id,title) VALUES(?,?)", [id, title])
    }

    func attach(_ file: SubtitleFile, to id: String) throws {
        try query("INSERT OR REPLACE INTO subtitles(movie,name,body,delay,enabled) VALUES(?,?,?,?,?)",
                  [id, file.name, file.text, String(file.delay), file.enabled ? "1" : "0"])
    }

    func subtitle(_ id: String) throws -> SubtitleFile? {
        var result: SubtitleFile?
        try query("SELECT name,body,delay,enabled FROM subtitles WHERE movie=?", [id]) { row in
            result = SubtitleFile(name: String(cString: sqlite3_column_text(row, 0)),
                                  text: String(cString: sqlite3_column_text(row, 1)),
                                  delay: sqlite3_column_double(row, 2), enabled: sqlite3_column_int(row, 3) != 0)
        }
        return result
    }

    func adjustSubtitle(_ id: String, delay: Double, enabled: Bool) throws {
        try query("UPDATE subtitles SET delay=?,enabled=? WHERE movie=?", [String(delay), enabled ? "1" : "0", id])
    }

    func detachSubtitle(_ id: String) throws {
        try query("DELETE FROM subtitles WHERE movie=?", [id])
    }
    // Movie deletion and its pending file cleanup are committed atomically.
    func removeCopy(_ id: String) throws {
        try query("DELETE FROM movies WHERE id=?", [id])
    }

    func pendingRemovals() throws -> [String] {
        var ids = [String]()
        try query("SELECT id FROM pending_removals WHERE NOT EXISTS (SELECT 1 FROM movies WHERE movies.id=pending_removals.id)") { row in
            ids.append(String(cString: sqlite3_column_text(row, 0)))
        }
        return ids
    }

    func acknowledgeRemoval(_ id: String) throws {
        try query("DELETE FROM pending_removals WHERE id=?", [id])
    }

    static func importedURL(_ id: String, in folder: URL) -> URL? {
        guard id.count > 37, UUID(uuidString: String(id.prefix(36))) != nil,
              id.dropFirst(36).first == ".",
              id.dropFirst(37).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return folder.appendingPathComponent(id, isDirectory: false)
    }

    func toggle(_ id: String) throws {
        try query("UPDATE movies SET favorite=1-favorite WHERE id=?", [id])
    }
    func transaction(_ body: () throws -> Void) throws {
        try query("BEGIN IMMEDIATE")
        do {
            try body()
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
    }

    func organize(_ id: String, collection: String, tags: String) throws {
        try query("UPDATE organization SET collection=?,tags=? WHERE movie=?", [collection, tags, id])
    }
    func queue(_ id: String) throws {
        try query("UPDATE organization SET queued=1-queued WHERE movie=?", [id])
    }
    func watched(_ value: Bool, id: String) throws {
        try query("UPDATE organization SET watched=? WHERE movie=?", [value ? "1" : "0", id])
    }
    func bookmark(_ id: String, at seconds: Double, title: String) throws {
        guard seconds.isFinite, seconds >= 0 else { throw Failure.invalidPosition }
        try query("INSERT INTO bookmarks(id,movie,seconds,title) VALUES(?,?,?,?)",
                  [UUID().uuidString, id, String(seconds), title])
    }
    func removeBookmark(_ id: String, movie: String) throws {
        try query("DELETE FROM bookmarks WHERE id=? AND movie=?", [id, movie])
    }
    func bookmarks(_ id: String) throws -> [Bookmark] {
        var result = [Bookmark]()
        try query("SELECT id,seconds,title FROM bookmarks WHERE movie=? ORDER BY seconds,id", [id]) { row in
            result.append(Bookmark(id: String(cString: sqlite3_column_text(row, 0)),
                                   seconds: sqlite3_column_double(row, 1),
                                   title: String(cString: sqlite3_column_text(row, 2))))
        }
        return result
    }
    // Each import is an immutable copy with a new UUID, even for the same filename.
    func cache(_ segment: PreviewSegment, id: String, version: Int) throws {
        try query("INSERT OR REPLACE INTO previews(movie,version,start,length) VALUES(?,?,?,?)",
                  [id, String(version), String(segment.start), String(segment.length)])
    }
    func cached(id: String, version: Int) throws -> PreviewSegment? {
        var result: PreviewSegment?
        try query("SELECT start,length FROM previews WHERE movie=? AND version=?", [id, String(version)]) { row in
            result = PreviewSegment(start: sqlite3_column_double(row, 0), length: sqlite3_column_double(row, 1))
        }
        return result
    }
    func save(_ seconds: Double, id: String, session: Session) throws {
        guard session == .playback else { return }
        guard seconds.isFinite, seconds >= 0 else { throw Failure.invalidPosition }
        try query("UPDATE movies SET position=? WHERE id=?", [String(seconds), id])
    }
    func list() throws -> [Movie] {
        var movies = [Movie]()
        try query("SELECT id,title,position,favorite,watched,queued,collection,tags FROM movies JOIN organization ON movie=id ORDER BY movies.rowid DESC") { row in
            movies.append(decodeMovie(row))
        }
        return movies
    }

    func savedTitles() throws -> [Movie] {
        var movies = [Movie]()
        try query("SELECT id,title,position,favorite,watched,queued,collection,tags FROM movies JOIN organization ON movie=id WHERE queued=1 OR favorite=1 ORDER BY movies.rowid DESC") { row in
            movies.append(decodeMovie(row))
        }
        return movies
    }

    func previousPlays() throws -> [Movie] {
        var movies = [Movie]()
        try query("SELECT id,title,position,favorite,watched,queued,collection,tags FROM movies JOIN organization ON movie=id WHERE watched=1 OR position>0 ORDER BY movies.rowid DESC LIMIT 20") { row in
            movies.append(decodeMovie(row))
        }
        return movies
    }

    func movie(id: String) throws -> Movie? {
        var result: Movie?
        try query("SELECT id,title,position,favorite,watched,queued,collection,tags FROM movies JOIN organization ON movie=id WHERE id=?", [id]) { row in
            result = decodeMovie(row)
        }
        return result
    }

    private func decodeMovie(_ row: OpaquePointer) -> Movie {
        Movie(id: String(cString: sqlite3_column_text(row, 0)),
                                title: String(cString: sqlite3_column_text(row, 1)),
                                position: sqlite3_column_double(row, 2),
                                favorite: sqlite3_column_int(row, 3) != 0,
                                watched: sqlite3_column_int(row, 4) != 0,
                                queued: sqlite3_column_int(row, 5) != 0,
                                collection: String(cString: sqlite3_column_text(row, 6)),
                                tags: String(cString: sqlite3_column_text(row, 7)))
    }
}
