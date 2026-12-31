import Foundation

enum NetworkProblem: LocalizedError {
    case address, insecure, credentials, connection, permission, unsupported, changed, listing, redirect, response
    var errorDescription: String? {
        switch self {
        case .address: return "Check the server address. Enter credentials in the separate fields."
        case .insecure: return "HTTP requires a local address and explicit permission. Use HTTPS for other hosts."
        case .credentials: return "Use HTTPS for web credentials or private links. Enter both username and password."
        case .connection: return "Connection failed. Check the server, certificate, local network permission and sign-in details."
        case .permission: return "Access denied. Check your credentials and read permissions."
        case .unsupported: return "A seekable video file is required. The server must support byte ranges."
        case .changed: return "The file changed on the server. Reopen it to continue."
        case .listing: return "Could not read this folder. Check the WebDAV collection URL or SMB share name."
        case .redirect: return "Use the final server address. Redirects are blocked to keep credentials on the original server."
        case .response: return "The server returned incomplete or invalid data."
        }
    }
}

enum SourceKind: String, CaseIterable {
    case direct = "HTTP / HTTPS", dav = "WebDAV", smb = "SMB"
}

struct NetworkEntry: Identifiable, Hashable {
    let url: URL
    let folder: Bool
    var revision: String = ""
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum NetworkPolicy {
    static func endpoint(_ input: String, kind: SourceKind, allowHTTP: Bool, hasCredentials: Bool) throws -> URL {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains("\\"), var parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 1),
              !parts.path.contains("\\"), !parts.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !parts.path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              !parts.percentEncodedPath.lowercased().contains("%2f"),
              kind == .direct || parts.query == nil else { throw NetworkProblem.address }
        if kind == .smb {
            guard scheme == "smb", !parts.path.split(separator: "/").isEmpty else { throw NetworkProblem.address }
        } else {
            guard ["http", "https"].contains(scheme) else { throw NetworkProblem.address }
            if scheme == "http" {
                guard allowHTTP, local(host) else { throw NetworkProblem.insecure }
                guard !hasCredentials, parts.query == nil else { throw NetworkProblem.credentials }
            }
        }
        if kind != .direct && !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        guard let url = parts.url else { throw NetworkProblem.address }
        return url
    }

    private static func local(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host == "[::1]" { return true }
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let ip = fields.compactMap { UInt8($0) }
        guard fields.count == 4, ip.count == 4, ip.map({ String($0) }).joined(separator: ".") == host else { return false }
        return ip[0] == 127 || ip[0] == 10 || (ip[0] == 192 && ip[1] == 168)
            || (ip[0] == 172 && (16...31).contains(ip[1]))
    }

    static func child(_ href: String, of base: URL, folder: Bool) -> URL? {
        guard !href.contains("\\"), let url = URL(string: href, relativeTo: base)?.absoluteURL,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              url.scheme == base.scheme, url.host?.lowercased() == base.host?.lowercased(), url.port == base.port,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !parts.percentEncodedPath.lowercased().contains("%2f"),
              !parts.path.contains("\\"), !parts.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let path = parts.path.split(separator: "/")
        let parent = base.path.split(separator: "/")
        guard path.count == parent.count + 1, path.starts(with: parent), let name = path.last,
              name != ".", name != "..", !name.contains("%") else { return nil }
        return base.appendingPathComponent(String(name), isDirectory: folder)
    }

    static func total(_ header: String?, expected: Range<Int64>) throws -> Int64 {
        guard let header, header.lowercased().hasPrefix("bytes \(expected.lowerBound)-\(expected.upperBound - 1)/"),
              let tail = header.split(separator: "/", omittingEmptySubsequences: false).last,
              let total = Int64(tail), total >= expected.upperBound, total > 0,
              header.filter({ $0 == "/" }).count == 1 else { throw NetworkProblem.response }
        return total
    }
}

final class DAVListing: NSObject, XMLParserDelegate {
    private let base: URL
    private var rows = [NetworkEntry]()
    private var href = ""
    private var folder = false
    private var reading = false
    private var inResponse = false
    private var sawCollection = false

    init(base: URL) { self.base = base }

    func parse(_ data: Data) throws -> [NetworkEntry] {
        guard data.count <= 2_097_152, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw NetworkProblem.listing }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), sawCollection else { throw NetworkProblem.listing }
        return Dictionary(grouping: rows, by: \.url).compactMap { $0.value.first }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard namespaceURI == "DAV:" else { return }
        switch elementName {
        case "multistatus": sawCollection = true
        case "response": href = ""; folder = false; inResponse = true
        case "href": reading = inResponse && href.isEmpty
        case "collection": folder = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if reading { href += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard namespaceURI == "DAV:" else { return }
        if elementName == "href" { reading = false }
        if elementName == "response" {
            inResponse = false
            if let child = NetworkPolicy.child(href.trimmingCharacters(in: .whitespacesAndNewlines), of: base, folder: folder) {
                rows.append(NetworkEntry(url: child, folder: folder))
            }
        }
    }
}
