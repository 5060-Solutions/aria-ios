import Foundation

// MARK: - Company directory
//
// GET /api/v1/me/directory and its photos, and the signed-in person's own
// photo (PUT/DELETE /api/v1/me/photo). All take the extension-login JWT and
// the watch's device token. A PBX without the routes answers 404 or 405:
// the directory is then simply not offered.

/// What `GET /me/directory` gave.
public enum DirectoryFetch: Equatable, Sendable {
    /// A new listing, and the ETag to send next time.
    case updated(DirectoryListing, etag: String?)
    /// 304: the copy held is current.
    case notModified
    /// 404 or 405: this PBX has no directory.
    case unavailable
}

/// What a photo request gave.
public enum DirectoryPhotoFetch: Equatable, Sendable {
    case image(Data, etag: String?)
    /// 304: the copy held is current.
    case notModified
    /// 404: no photo (or not one this credential may see).
    case missing
}

extension PbxApiClient {
    /// 404 and 405 mean the PBX predates the route.
    public static func isRouteMissing(_ status: Int) -> Bool { status == 404 || status == 405 }

    /// The error for a route this PBX does not have.
    public struct RouteUnavailable: Error, Equatable {
        public init() {}
    }

    /// GET /api/v1/me/directory, conditional on `ifNoneMatch` (the ETag of
    /// the copy held).
    public func directory(jwt: String, ifNoneMatch: String?) async throws -> DirectoryFetch {
        var request = URLRequest(url: try url(path: "/api/v1/me/directory"))
        prepare(&request, method: "GET", jwt: jwt, accept: "application/json", ifNoneMatch: ifNoneMatch)
        let (data, http) = try await exchange(request)
        switch http.statusCode {
        case 200..<300:
            let listing = try decode(DirectoryListing.self, from: data)
            let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.isEmpty ? nil : $0 }
            return .updated(listing, etag: etag)
        case 304:
            return .notModified
        case let code where Self.isRouteMissing(code):
            return .unavailable
        default:
            throw httpError(http.statusCode, data)
        }
    }

    /// A directory photo: `path` is the entry's `photo.url`, resolved against
    /// the API's own origin (never another host: the request carries the
    /// JWT), with `?size=` added.
    public func directoryPhoto(jwt: String, path: String, size: DirectoryPhotoSize,
                               ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        var request = URLRequest(url: try directoryPhotoURL(path, size: size))
        prepare(&request, method: "GET", jwt: jwt, accept: "image/*", ifNoneMatch: ifNoneMatch)
        let (data, http) = try await exchange(request)
        switch http.statusCode {
        case 200..<300:
            guard !data.isEmpty else { return .missing }
            let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.isEmpty ? nil : $0 }
            return .image(data, etag: etag)
        case 304:
            return .notModified
        case 404:
            return .missing
        default:
            throw httpError(http.statusCode, data)
        }
    }

    /// The URL a photo path resolves to. Relative paths join the API base;
    /// an absolute URL must be on the API's own scheme, host and port.
    public func directoryPhotoURL(_ path: String, size: DirectoryPhotoSize) throws -> URL {
        guard let base = URLComponents(string: baseUrl) else { throw ApiError.invalidURL }
        var components: URLComponents
        if path.hasPrefix("/") && !path.hasPrefix("//") {
            guard let joined = URLComponents(string: baseUrl + path) else { throw ApiError.invalidURL }
            components = joined
        } else {
            guard let absolute = URLComponents(string: path),
                  absolute.scheme?.lowercased() == base.scheme?.lowercased(),
                  absolute.host?.lowercased() == base.host?.lowercased(),
                  absolute.port == base.port else { throw ApiError.invalidURL }
            components = absolute
        }
        guard !components.path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw ApiError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "size", value: String(size.rawValue))]
        components.fragment = nil
        guard let url = components.url else { throw ApiError.invalidURL }
        return url
    }

    /// PUT /api/v1/me/photo with the image as the raw body (JPEG, PNG or
    /// WebP, at most 5 MB). Throws `RouteUnavailable` on 404/405.
    public func uploadMyPhoto(jwt: String, data: Data, contentType: String) async throws {
        var request = URLRequest(url: try url(path: "/api/v1/me/photo"))
        prepare(&request, method: "PUT", jwt: jwt, accept: "application/json", ifNoneMatch: nil)
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        request.timeoutInterval = 60
        try check(try await exchange(request))
    }

    /// DELETE /api/v1/me/photo. Throws `RouteUnavailable` on 405 (a 404 is
    /// taken as "no photo", which is the goal).
    public func deleteMyPhoto(jwt: String) async throws {
        var request = URLRequest(url: try url(path: "/api/v1/me/photo"))
        prepare(&request, method: "DELETE", jwt: jwt, accept: "application/json", ifNoneMatch: nil)
        let (data, http) = try await exchange(request)
        if http.statusCode == 404 { return }
        try check((data, http))
    }

    private func check(_ answer: (Data, HTTPURLResponse)) throws {
        let (data, http) = answer
        guard (200..<300).contains(http.statusCode) else {
            if Self.isRouteMissing(http.statusCode) { throw RouteUnavailable() }
            throw httpError(http.statusCode, data)
        }
    }

    private func url(path: String) throws -> URL {
        guard let url = URL(string: baseUrl + path) else { throw ApiError.invalidURL }
        return url
    }

    private func prepare(_ request: inout URLRequest, method: String, jwt: String, accept: String,
                         ifNoneMatch: String?) {
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        // The conditional request is ours: the URL cache must neither answer
        // it nor turn the 304 into a 200.
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
    }

    private func httpError(_ status: Int, _ data: Data) -> ApiError {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = json?["error"] as? String ?? String(data: data, encoding: .utf8) ?? ""
        return .httpError(statusCode: status, message: message)
    }
}
