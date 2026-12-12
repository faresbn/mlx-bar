// SPDX-License-Identifier: Apache-2.0
//
// The few Hub API calls the downloader's check needs (notes/models-and-hub.md
// §3). The transfer itself is `hf download`'s (plan §12, O1); this only reads
// what mlx-bar checks before starting and verifies after.
//
//   GET /api/models/<repo>/revision/<rev>      the commit, `gated`
//   GET /api/models/<repo>/tree/<sha>?recursive=true
//                                              every file, its size, its git
//                                              blob id, and SHA-256 for LFS
//                                              and Xet files (`lfs.oid`);
//                                              pages follow `Link: rel=next`
//   GET /<repo>/resolve/<sha>/<file>           the small JSON files, for the
//                                              code check and the memory fit
//
// The Hub's reasons come back in `X-Error-Code` (GatedRepo, RepoNotFound,
// RevisionNotFound, EntryNotFound) and `X-Error-Message` (checked
// 2026-11-15: a missing revision is 404 RevisionNotFound; an unknown repo is
// 401 with no code when anonymous; a gated file is 401 GatedRepo). HTTPS
// only. No token unless one is given, and it goes only to the Hub.

import Foundation

/// Fetches one request. Injected so tests serve a fake Hub.
public typealias HubTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public struct HubListing: Sendable, Equatable {
    public var repo: String
    public var revision: String
    public var gated: Bool
    public var files: [HubFile]
    /// Small top-level JSON files (config.json and the like), by path.
    public var jsonFiles: [String: Data]
}

public struct HubClient: Sendable {
    public var endpoint: URL
    public var token: String?
    public var transport: HubTransport

    public init(endpoint: URL = URL(string: "https://huggingface.co")!, token: String? = nil, transport: @escaping HubTransport = HubClient.urlSession) {
        self.endpoint = endpoint
        self.token = token
        self.transport = transport
    }

    /// Ephemeral: no cookies, no cache, no proxy settings from a profile
    /// beyond the system's.
    public static let urlSession: HubTransport = { request in
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 120
        return URLSession(configuration: c)
    }()

    /// A JSON file at the revision is read only if the Hub stores it in git
    /// (not LFS) and it's no bigger than this.
    static let smallJSONLimit: Int64 = 4 * 1024 * 1024
    static let maxPages = 50

    public func listing(repo: String, revision: String) async throws(DownloadError) -> HubListing {
        guard endpoint.scheme == "https" else { throw .network("mlx-bar downloads over HTTPS only") }

        // The commit, and whether it's gated.
        let info = try await getJSON(api(["models"] + repo.split(separator: "/").map(String.init) + ["revision", revision]), repo: repo, revision: revision)
        guard let dict = info as? [String: Any] else { throw .badListing("the repo's information isn't an object") }
        guard let sha = dict["sha"] as? String, DownloadSafety.isCommit(sha) else {
            throw .badListing("no commit for revision \(revision)")
        }
        let gated: Bool = {
            if let b = dict["gated"] as? Bool { return b }
            if let s = dict["gated"] as? String { return !s.isEmpty && s != "false" }
            return false
        }()
        if gated && token == nil {
            throw .gated(repo: repo, reason: "This repo is gated (\(dict["gated"].map { "\($0)" } ?? "yes")).")
        }

        // Every file at that commit.
        var files: [HubFile] = []
        var next: URL? = api(["models"] + repo.split(separator: "/").map(String.init) + ["tree", sha], query: [URLQueryItem(name: "recursive", value: "true")])
        var pages = 0
        while let url = next {
            pages += 1
            guard pages <= Self.maxPages else { throw .badListing("more than \(Self.maxPages) pages of files") }
            let (data, response) = try await get(url, repo: repo, revision: sha)
            guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                throw .badListing("the file list isn't a list")
            }
            for e in entries where (e["type"] as? String) == "file" {
                guard let path = e["path"] as? String else { throw .badListing("a file without a path") }
                guard let size = (e["size"] as? NSNumber)?.int64Value, size >= 0 else { throw .badListing("\(path) has no size") }
                // Every file needs a checksum mlx-bar can verify: sha256 for a
                // large (LFS) file, the git object id for a small one. One
                // without is refused, never checked by size alone (R4,
                // consultation 7).
                let lfs = e["lfs"] as? [String: Any]
                let sha256 = (lfs?["oid"] as? String).map { $0.lowercased() }
                let oid = (e["oid"] as? String).map { $0.lowercased() }
                if lfs != nil {
                    guard let sha256, DownloadSafety.isHex(sha256, count: 64) else { throw .badListing("\(path) has no valid checksum") }
                } else {
                    guard let oid, DownloadSafety.isHex(oid, count: 40) else { throw .badListing("\(path) has no valid checksum") }
                }
                files.append(HubFile(path: path, size: size, sha256: sha256, gitOID: lfs == nil ? oid : nil))
            }
            next = Self.nextLink(response.value(forHTTPHeaderField: "Link"))
            if let n = next, n.scheme != "https" || n.host != endpoint.host { throw .badListing("the next page points elsewhere") }
        }
        guard !files.isEmpty else { throw .badListing("the repo has no files at \(sha)") }

        // Small top-level JSON: what the code check and the memory fit read.
        // Read only after the names pass, so nothing is fetched by a name
        // mlx-bar would refuse.
        try DownloadSafety.checkNames(files.map(\.path))
        var json: [String: Data] = [:]
        for f in files where !f.path.contains("/") && f.path.hasSuffix(".json") && f.sha256 == nil && f.size <= Self.smallJSONLimit {
            let url = endpoint.appendingPathComponent(repo).appendingPathComponent("resolve").appendingPathComponent(sha).appendingPathComponent(f.path)
            let (data, _) = try await get(url, repo: repo, revision: sha)
            json[f.path] = data
        }
        return HubListing(repo: repo, revision: sha, gated: gated, files: files.sorted { $0.path < $1.path }, jsonFiles: json)
    }

    // MARK: -

    func api(_ parts: [String], query: [URLQueryItem] = []) -> URL {
        var url = endpoint.appendingPathComponent("api")
        for p in parts { url = url.appendingPathComponent(p) }
        guard !query.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.queryItems = query
        return c.url ?? url
    }

    func getJSON(_ url: URL, repo: String, revision: String) async throws(DownloadError) -> Any {
        let (data, _) = try await get(url, repo: repo, revision: revision)
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw .badListing("not JSON") }
        return object
    }

    func get(_ url: URL, repo: String, revision: String) async throws(DownloadError) -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("mlx-bar", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, url.host == endpoint.host { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport(request)
        } catch let e as URLError {
            throw .network(e.localizedDescription)
        } catch {
            throw .network("\(error)")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.error(status: response.statusCode, code: response.value(forHTTPHeaderField: "X-Error-Code"),
                             message: response.value(forHTTPHeaderField: "X-Error-Message"), repo: repo, revision: revision)
        }
        return (data, response)
    }

    static func error(status: Int, code: String?, message: String?, repo: String, revision: String) -> DownloadError {
        switch code {
        case "GatedRepo": return .gated(repo: repo, reason: message)
        case "RevisionNotFound": return .revisionNotFound(repo: repo, revision: revision, reason: message)
        case "RepoNotFound": return .repoNotFound(repo: repo, reason: message)
        default: break
        }
        switch status {
        case 401, 404: return .repoNotFound(repo: repo, reason: message)
        case 429: return .rateLimited(reason: message)
        default: return .hub(status: status, reason: message)
        }
    }

    /// `<https://…>; rel="next"` from a Link header.
    static func nextLink(_ header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let pieces = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count >= 2, pieces.dropFirst().contains(where: { $0 == "rel=\"next\"" || $0 == "rel=next" }) else { continue }
            let raw = pieces[0].trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return URL(string: raw)
        }
        return nil
    }
}
