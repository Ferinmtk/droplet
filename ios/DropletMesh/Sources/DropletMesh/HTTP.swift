import Foundation

/// The little HTTP/1.1 the mesh port speaks (docs/mesh.md §9.3 to §9.5): request and response
/// heads, JSON bodies with a Content-Length and single byte ranges.
public struct HTTPHead {
    public var startLine: [String]
    /// Header names are lowercase.
    public var headers: [String: String]

    public subscript(_ name: String) -> String? { headers[name.lowercased()] }

    static let reasons: [Int: String] = [
        101: "Switching Protocols", 200: "OK", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden",
        404: "Not Found", 405: "Method Not Allowed", 409: "Conflict", 410: "Gone", 413: "Payload Too Large",
        416: "Range Not Satisfiable", 429: "Too Many Requests", 500: "Internal Server Error",
    ]

    /// Parses a head that ends with its blank line (CRLF CRLF). nil if it's malformed.
    public static func parse(_ data: Data) -> HTTPHead? {
        // strip the blank line as bytes: in a Swift String "\r\n" is one Character
        let end = Data("\r\n\r\n".utf8)
        let body = data.count >= 4 && data.suffix(4) == end ? data.dropLast(4) : data
        guard let text = String(data: Data(body), encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let k = String(line[..<colon])
            guard !k.isEmpty, k == k.trimmingCharacters(in: .whitespaces) else { return nil }
            headers[k.lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return HTTPHead(startLine: parts, headers: headers)
    }

    // --- requests ---

    public var method: String { startLine[0] }
    /// The path without its query.
    public var path: String { String(startLine[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]) }
    public var isRequest: Bool { startLine.count == 3 && startLine[2].hasPrefix("HTTP/1.") && !startLine[1].contains(" ") }

    public static func parseRequest(_ data: Data) -> HTTPHead? {
        guard let h = parse(data), h.isRequest else { return nil }
        return h
    }

    // --- responses ---

    public var status: Int { Int(startLine[1]) ?? 0 }

    public static func parseResponse(_ data: Data) -> HTTPHead? {
        guard let h = parse(data), h.startLine[0].hasPrefix("HTTP/1."), Int(h.startLine[1]) != nil else { return nil }
        return h
    }

    /// A request head, in order.
    public static func request(_ method: String, _ path: String, headers: [(String, String)]) -> Data {
        var s = "\(method) \(path) HTTP/1.1\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }

    /// A response head, in order.
    public static func response(_ status: Int, headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(reasons[status] ?? "Unknown")\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }

    /// A JSON response, as the reference's `_respond`.
    public static func jsonResponse(_ status: Int, _ body: JSON, close: Bool) -> Data {
        let data = JSONCoding.encode(body)
        var out = response(status, headers: [
            ("Content-Type", "application/json"), ("Content-Length", String(data.count)),
            ("Connection", close ? "close" : "keep-alive"), ("Server", "droplet-ios"),
        ])
        out.append(data)
        return out
    }
}

/// A `Range` header against a file of `size` bytes (files.py parse_range).
public enum ByteRange: Equatable {
    /// No range or a form that isn't supported: the whole file.
    case whole
    /// First and last byte, inclusive.
    case range(Int64, Int64)
    case unsatisfiable

    public static func parse(_ header: String?, size: Int64) -> ByteRange {
        guard let header = header, !header.isEmpty else { return .whole }
        let pattern = "^\\s*bytes\\s*=\\s*(\\d*)\\s*-\\s*(\\d*)\\s*$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) else { return .whole }
        func group(_ i: Int) -> String {
            guard let r = Range(m.range(at: i), in: header) else { return "" }
            return String(header[r])
        }
        let a = group(1), b = group(2)
        if a.isEmpty && b.isEmpty { return .whole }
        if a.isEmpty {
            guard let n = Int64(b) else { return .whole }
            if n == 0 || size == 0 { return .unsatisfiable }
            return .range(max(0, size - n), size - 1)
        }
        guard let first = Int64(a) else { return .whole }
        let last = b.isEmpty ? size - 1 : (Int64(b) ?? (size - 1))
        if first >= size || last < first { return .unsatisfiable }
        return .range(first, min(last, size - 1))
    }

    /// `Content-Range: bytes a-b/size` → (a, b, size).
    public static func parseContentRange(_ v: String?) -> (Int64, Int64, Int64)? {
        guard let v = v else { return nil }
        let parts = v.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "/" }).map(String.init)
        guard parts.count == 4, parts[0] == "bytes", let a = Int64(parts[1]), let b = Int64(parts[2]),
              let n = Int64(parts[3]) else { return nil }
        return (a, b, n)
    }
}
