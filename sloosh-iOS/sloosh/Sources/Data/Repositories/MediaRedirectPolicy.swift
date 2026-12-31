import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Policy for a URLSession redirect callback (default/ephemeral sessions).
/// Initial provider/resolver requests and background transfer routing are separate.
enum MediaRedirectPolicy {
    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL?) {
            guard let url,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = components.host?.lowercased(), !host.isEmpty,
                  components.user == nil, components.password == nil else { return nil }
            let port = components.port ?? (scheme == "https" ? 443 : 80)
            guard (1...65535).contains(port) else { return nil }
            self.scheme = scheme
            self.host = host
            self.port = port
        }

        var serialized: String? {
            var c = URLComponents()
            c.scheme = scheme
            c.host = host
            if port != (scheme == "https" ? 443 : 80) { c.port = port }
            return c.string
        }
    }

    private static let ordinaryHeaders = ["Range", "Accept", "User-Agent"]
    // Never manually copy hop-by-hop or destination-managed fields from another request.
    private static let destinationManagedHeaders: Set<String> = [
        "host", "cookie", "proxy-authorization", "connection", "proxy-connection",
        "transfer-encoding", "content-length", "keep-alive", "upgrade", "te", "trailer"
    ]
    /// Narrow allowlist for a proposed redirected media GET/HEAD, not the normal
    /// upstream request. Unknown/custom header values have no approved cross-origin scope.
    private static let crossOriginOrdinaryHeaders: Set<String> = [
        "range", "accept", "user-agent", "accept-encoding", "accept-language",
        "cache-control", "pragma"
    ]

    static func redirectedRequest(
        _ proposed: URLRequest,
        responseURL: URL?,
        currentRequest: URLRequest?,
        originalRequest: URLRequest?
    ) -> URLRequest? {
        guard let url = proposed.url, let destination = Origin(url) else { return nil }

        let source = Origin(responseURL)
        let currentOrigin = Origin(currentRequest?.url)
        let originalOrigin = Origin(originalRequest?.url)
        // Do not let a secure request become a cleartext request, including
        // another hop after HTTPS. Legacy HTTP→HTTP public-media redirects can
        // still be followed, without manually carried credentials.
        guard destination.scheme == "https" ||
            (source?.scheme == "http" && currentOrigin?.scheme == "http" && originalOrigin?.scheme == "http")
        else { return nil }

        let sameSecureOrigin = destination.scheme == "https"
            && destination == source && destination == currentOrigin
            && destination == originalOrigin

        // Redirecting authenticated request bodies (307/308 etc.) across
        // origins is not part of this GET/HEAD media contract. Reject rather
        // than silently changing the method or forwarding private bytes.
        let method = proposed.httpMethod?.uppercased() ?? "GET"
        if !sameSecureOrigin {
            guard (method == "GET" || method == "HEAD"),
                  proposed.httpBody == nil, proposed.httpBodyStream == nil
            else { return nil }
        }

        // Rebuild from a fresh request, rather than trying to clear inherited
        // headers on a URLRequest copied from URLSession. Foundation's header
        // dictionary replacement behavior is not a security boundary.
        var output = URLRequest(url: url, cachePolicy: proposed.cachePolicy, timeoutInterval: proposed.timeoutInterval)
        output.httpMethod = proposed.httpMethod
        output.networkServiceType = proposed.networkServiceType
        output.allowsCellularAccess = proposed.allowsCellularAccess
        #if canImport(Darwin)
        output.allowsExpensiveNetworkAccess = proposed.allowsExpensiveNetworkAccess
        output.allowsConstrainedNetworkAccess = proposed.allowsConstrainedNetworkAccess
        #endif
        // A cross-origin transition must not pick up a source-domain cookie,
        // even on sibling hosts. Do not re-enable cookies after a bounce.
        output.httpShouldHandleCookies = sameSecureOrigin && proposed.httpShouldHandleCookies
            && (currentRequest?.httpShouldHandleCookies ?? false)

        for (field, value) in proposed.allHTTPHeaderFields ?? [:] {
            guard crossOriginOrdinaryHeaders.contains(field.lowercased()) else { continue }
            output.setValue(value, forHTTPHeaderField: field)
        }
        let safeSource = currentRequest ?? originalRequest
        for field in ordinaryHeaders {
            if let value = safeSource?.value(forHTTPHeaderField: field) {
                output.setValue(value, forHTTPHeaderField: field)
            }
        }

        if sameSecureOrigin, let currentRequest {
            // Only a same-secure-origin redirect can carry a proposed body.
            if let body = proposed.httpBody {
                output.httpBody = body
            } else if let stream = proposed.httpBodyStream {
                output.httpBodyStream = stream
            }
            output.mainDocumentURL = proposed.mainDocumentURL
            // Keep the current request's provider-specific auth and browsing
            // context on the exact HTTPS origin. A redirect that previously
            // stripped them cannot resurrect the original or proposed values.
            for (field, value) in currentRequest.allHTTPHeaderFields ?? [:] {
                guard !destinationManagedHeaders.contains(field.lowercased()) else { continue }
                output.setValue(value, forHTTPHeaderField: field)
            }
            return output
        }

        // Only origin-level context is needed for ordinary media routing.
        // Do not leak a captured iframe referer path/query/userinfo to a new
        // site. Do not emit context on insecure redirects.
        if destination.scheme == "https" {
            if let ref = safeSource?.value(forHTTPHeaderField: "Referer"),
               let url = URL(string: ref),
               let origin = Origin(url),
               let serialized = origin.serialized {
                output.setValue(serialized + "/", forHTTPHeaderField: "Referer")
            }
            if let originValue = safeSource?.value(forHTTPHeaderField: "Origin") {
                if originValue == "null" {
                    output.setValue(originValue, forHTTPHeaderField: "Origin")
                } else if let url = URL(string: originValue),
                          let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                          c.path.isEmpty || c.path == "/",
                          c.query == nil, c.fragment == nil,
                          let origin = Origin(url), let serialized = origin.serialized {
                    output.setValue(serialized, forHTTPHeaderField: "Origin")
                }
            }
        }
        return output
    }
}
