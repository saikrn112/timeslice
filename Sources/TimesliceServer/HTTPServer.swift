import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A deliberately small HTTP/1.1 server: one request per connection, bodies up to 12 MB, for a screenshot on a note.
///
/// Hand-rolled to keep the package free of dependencies, and safe to keep this small because it never
/// faces a network. It binds to loopback, and Tailscale Serve in front does TLS and identity.
struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    /// Keys lowercased.
    let headers: [String: String]
    let body: Data
}

struct HTTPResponse {
    var status = 200
    var type = "application/json"
    var body = Data()
    var headers: [String: String] = [:]

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONEncoder().encode(value)) ?? Data("{}".utf8),
                     headers: ["Cache-Control": "no-store"])
    }

    static func error(_ status: Int, _ message: String) -> HTTPResponse {
        json(["error": message], status: status)
    }
}

final class HTTPServer: @unchecked Sendable {
    private let handler: @Sendable (HTTPRequest) -> HTTPResponse
    /// More than one person's phone and laptop ever need, few enough that a stuck client can't exhaust us.
    private let slots = DispatchSemaphore(value: 32)

    init(handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse) { self.handler = handler }

    struct BindError: Error, CustomStringConvertible {
        let description: String
    }

    /// Never returns once listening.
    func run(port: UInt16) throws -> Never {
        signal(SIGPIPE, SIG_IGN)
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw BindError(description: "socket: \(String(cString: strerror(errno)))") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        // Loopback only, and not configurable: the identity header is trustworthy exactly because
        // nothing but the local Tailscale daemon can reach this port.
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            throw BindError(description: "port \(port): \(String(cString: strerror(errno)))")
        }
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { usleep(50_000); continue }
            slots.wait()
            Thread.detachNewThread { [self] in
                serve(client)
                close(client)
                slots.signal()
            }
        }
    }

    private func serve(_ fd: Int32) {
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let response: HTTPResponse
        switch read(fd) {
        case .success(let request): response = handler(request)
        case .failure(let failure): response = .error(failure.status, "bad request")
        }
        write(response, to: fd)
    }

    private struct ReadFailure: Error { let status: Int }

    private func read(_ fd: Int32) -> Result<HTTPRequest, ReadFailure> {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let separator = Data("\r\n\r\n".utf8)
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else { return .failure(.init(status: 400)) }
            data.append(contentsOf: chunk[0..<n])
            headEnd = data.range(of: separator)
            if headEnd == nil, data.count > 65_536 { return .failure(.init(status: 431)) }
        }
        guard let headEnd else { return .failure(.init(status: 400)) }
        let lines = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3 else { return .failure(.init(status: 400)) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { return .failure(.init(status: 411)) }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= 12_582_912 else { return .failure(.init(status: 413)) }
        var body = Data(data[headEnd.upperBound...])
        while body.count < length {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else { return .failure(.init(status: 400)) }
            body.append(contentsOf: chunk[0..<n])
        }
        let target = start[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var query: [String: String] = [:]
        for pair in target.count > 1 ? target[1].split(separator: "&") : [] {
            let sides = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            query[sides[0]] = sides.count > 1 ? sides[1].removingPercentEncoding ?? "" : ""
        }
        return .success(HTTPRequest(method: String(start[0]), path: String(target[0]), query: query, headers: headers,
                                    body: body.prefix(length)))
    }

    private func write(_ response: HTTPResponse, to fd: Int32) {
        var headers = response.headers
        headers["Content-Type"] = response.type
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        headers["X-Content-Type-Options"] = "nosniff"
        headers["Referrer-Policy"] = "same-origin"
        headers["Content-Security-Policy"] =
            "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'self'"
        var out = Data("HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n".utf8)
        for (key, value) in headers { out.append(Data("\(key): \(value)\r\n".utf8)) }
        out.append(Data("\r\n".utf8))
        out.append(response.body)
        out.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                guard n > 0 else { return }
                sent += n
            }
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 413: return "Payload Too Large"
        default: return status < 500 ? "Request Error" : "Server Error"
        }
    }
}
