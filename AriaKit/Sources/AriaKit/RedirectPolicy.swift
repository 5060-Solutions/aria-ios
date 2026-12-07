import Foundation

// MARK: - Redirects

/// What a request does with an HTTP redirect.
///
/// The PBX API does not redirect the calls that carry credentials, so a
/// redirect there is either a misconfiguration or an attack, and following it
/// would re-send a body (the extension password, a push token) or a bearer
/// token to another place. Same rule as the desktop's login (aria #116) and
/// the core's gateway client.
public final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    public enum Mode {
        /// Stop at the redirect: the 3xx is the response.
        case never
        /// A GET the server may answer with a redirect to signed storage
        /// (voicemail audio, MMS pictures). Followed over https only, and the
        /// bearer token does not go to another origin.
        case signedGet
    }

    public let mode: Mode

    public init(_ mode: Mode) {
        self.mode = mode
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.decide(mode, original: task.originalRequest, redirect: request))
    }

    /// The request to follow, or nil to stop. Pure, for tests.
    public static func decide(_ mode: Mode, original: URLRequest?, redirect: URLRequest) -> URLRequest? {
        switch mode {
        case .never:
            return nil
        case .signedGet:
            guard redirect.url?.scheme?.lowercased() == "https",
                  redirect.httpMethod == nil || redirect.httpMethod == "GET" else { return nil }
            var next = redirect
            if origin(of: redirect.url) != origin(of: original?.url) {
                next.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            return next
        }
    }

    private static func origin(of url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased() else { return nil }
        return "\(url.scheme?.lowercased() ?? "")://\(host):\(url.port ?? 443)"
    }
}
