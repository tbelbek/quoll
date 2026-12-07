import Foundation
import Network

/// Settings for sharing this Mac's index with, and searching, other Macs on the
/// same Tailscale network. Both sides must hold the same token.
public struct TailnetSettings: Codable, Equatable, Sendable {
    /// Serve search and file downloads to tailnet peers that present the token.
    public var share: Bool
    /// Offer other Macs running Quoll as search targets.
    public var search: Bool
    public var token: String

    public init(share: Bool = false, search: Bool = false, token: String = "") {
        self.share = share
        self.search = search
        self.token = token
    }

    /// A token is required: an address on the tailnet only proves "a device on this account".
    public var canShare: Bool { share && token.count >= 16 }

    public static func newToken() -> String {
        String((0..<32).map { _ in "0123456789abcdef".randomElement()! })
    }
}

/// A Mac on the tailnet whose Quoll answered.
public struct TailnetDevice: Equatable, Sendable {
    public var name: String
    public var host: String

    public init(name: String, host: String) {
        self.name = name
        self.host = host
    }
}

public enum Tailnet {
    /// `WWW-Authenticate` value of a sharing Quoll; discovery looks for it.
    public static let challenge = "Bearer realm=\"Quoll\""

    /// Kind of peer address (IPv4-mapped IPv6 is unwrapped first).
    public static func classify(_ address: String) -> (loopback: Bool, tailnet: Bool) {
        let host = address.split(separator: "%").first.map(String.init) ?? address
        if let v6 = IPv6Address(host) {
            if v6.isLoopback { return (true, false) }
            if v6.isIPv4Mapped, let v4 = v6.asIPv4 { return classify(v4) }
            let b = [UInt8](v6.rawValue)
            return (false, b.count == 16 && b[0...5].elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]))   // fd7a:115c:a1e0::/48
        }
        if let v4 = IPv4Address(host) { return classify(v4) }
        return (false, false)
    }

    private static func classify(_ v4: IPv4Address) -> (loopback: Bool, tailnet: Bool) {
        let b = [UInt8](v4.rawValue)
        return (b[0] == 127, b[0] == 100 && b[1] & 0xC0 == 64)   // 100.64.0.0/10
    }

    /// Constant-time comparison of a presented token with ours.
    public static func tokenMatches(_ presented: String, _ expected: String) -> Bool {
        let a = Array(presented.utf8), b = Array(expected.utf8)
        guard !b.isEmpty, a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Query-string value with `+`, `&`, `=` and `#` escaped (the server reads `+` in `q` as a space).
    public static func encode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static let cli = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                      "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    /// Online macOS peers from `tailscale status --json` (name, first address).
    public static func peers() -> [TailnetDevice] {
        guard let tool = cli.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["status", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parsePeers(data)
    }

    public static func parsePeers(_ data: Data) -> [TailnetDevice] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peers = json["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer in
            guard peer["Online"] as? Bool == true, peer["OS"] as? String == "macOS",
                  let host = (peer["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }),
                  let name = peer["HostName"] as? String else { return nil }
            return TailnetDevice(name: name, host: host)
        }.sorted { $0.name < $1.name }
    }

    /// Searches this Mac (`local`, if given) and other Macs in parallel and merges
    /// them into one page; remote rows carry their Mac's name in `device`. A Mac
    /// that does not answer adds a warning, never local rows in its place.
    public static func search(_ options: QueryOptions, local: ((QueryOptions) -> QueryResult?)?,
                              remotes: [RemoteQuoll]) -> QueryResult? {
        let single = local == nil && remotes.count == 1
        var wide = options
        if !single {   // each source's top offset+limit, merged, then sliced
            wide.offset = 0
            wide.limit = options.offset + options.limit
        }
        var parts = [QueryResult?](repeating: nil, count: remotes.count + 1)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: remotes.count + 1) { i in
            var part: QueryResult?
            if i == remotes.count {
                part = local?(wide)
            } else if var answer = remotes[i].search(wide) {
                for j in answer.results.indices { answer.results[j].device = remotes[i].device.name }
                part = answer
            }
            lock.lock(); parts[i] = part; lock.unlock()
        }
        if let mine = parts[remotes.count], mine.warnings.contains("cancelled") { return mine }
        let silent = remotes.indices.filter { parts[$0] == nil }.map { remotes[$0].device.name }
        var result = single ? (parts[0] ?? QueryResult(query: options.query, count: 0, total: 0, tookMS: 0,
                                                     truncated: false, results: []))
                            : MultiSearch.merge(parts.compactMap { $0 }, options)
        if !silent.isEmpty {
            result.warnings.append("\(silent.joined(separator: ", ")) did not answer (offline or a different token)")
        }
        return result
    }

    /// Peers whose Quoll is sharing, probed in parallel. The token is not sent:
    /// only the Mac picked as the search target ever receives it.
    public static func discover(port: Int, timeout: TimeInterval = 1.5) -> [TailnetDevice] {
        let candidates = peers()
        var found = [Bool](repeating: false, count: candidates.count)
        let group = DispatchGroup()
        let lock = NSLock()
        for (i, device) in candidates.enumerated() {
            guard let url = URL(string: "http://\(device.host):\(port)/status") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            group.enter()
            RemoteQuoll.session.dataTask(with: request) { _, response, _ in
                let ok = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "WWW-Authenticate") == challenge
                lock.lock(); found[i] = ok; lock.unlock()
                group.leave()
            }.resume()
        }
        group.wait()
        return candidates.indices.filter { found[$0] }.map { candidates[$0] }
    }
}

/// Client for another Mac's Quoll HTTP server.
public final class RemoteQuoll {
    public let device: TailnetDevice
    private let base: String
    private let token: String
    private let timeout: TimeInterval
    /// One session for every remote: a session is never freed until invalidated.
    static let session = URLSession(configuration: .ephemeral)

    public init(device: TailnetDevice, port: Int, token: String, timeout: TimeInterval = 10) {
        self.device = device
        self.token = token
        self.timeout = timeout
        base = "http://\(device.host):\(port)"   // peers are IPv4 (parsePeers)
    }

    private func request(_ pathAndQuery: String) -> URLRequest? {
        guard let url = URL(string: base + pathAndQuery) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func get<T: Decodable>(_ pathAndQuery: String, as type: T.Type) -> T? {
        guard let request = request(pathAndQuery) else { return nil }
        var result: T?
        let done = DispatchSemaphore(value: 0)
        Self.session.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            result = try? decoder.decode(T.self, from: data)
        }.resume()
        done.wait()
        return result
    }

    public func status() -> CatalogStatus? { get("/status", as: CatalogStatus.self) }

    public func search(_ options: QueryOptions) -> QueryResult? {
        get("/search?json=1&q=\(Tailnet.encode(options.query))&limit=\(options.limit)&offset=\(options.offset)"
            + "&sort=\(options.sort.rawValue)&asc=\(options.ascending ? 1 : 0)", as: QueryResult.self)
    }

    /// Streams a remote file into `folder` (never held in memory) under a name
    /// that does not exist yet; returns the local file.
    public func download(_ path: String, to folder: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        guard let request = request("/file?path=\(Tailnet.encode(path))") else {
            completion(.failure(URLError(.badURL))); return
        }
        Self.session.downloadTask(with: request) { temp, response, error in
            if let error { completion(.failure(error)); return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let temp else {
                completion(.failure(NSError(domain: "Quoll.Remote", code: code, userInfo: [
                    NSLocalizedDescriptionKey: "\(self.device.name) refused the download (HTTP \(code))"])))
                return
            }
            do {
                let target = Self.freeName((path as NSString).lastPathComponent, in: folder)
                try FileManager.default.moveItem(at: temp, to: target)
                completion(.success(target))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    /// `name`, else `name 2.ext`, `name 3.ext`, … like Finder.
    static func freeName(_ name: String, in folder: URL) -> URL {
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
