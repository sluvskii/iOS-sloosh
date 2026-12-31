import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Account-level provider keys (legacy catalog fallback only) must never be
/// disclosed to a host selected solely by cached preferences or endpoint.json.
/// The provider's canonical API is the only approved recipient in this release.
/// An alternate account-key proxy requires its own trusted client policy update.
public enum AllohaAccountCatalogOriginPolicy {
    public static let canonicalBase = "https://api.alloha.tv"
    private static let providerHost = "api.alloha.tv"

    private static func isApprovedOrigin(_ components: URLComponents) -> Bool {
        components.scheme?.lowercased() == "https" &&
        components.host?.lowercased() == providerHost &&
        (components.port == nil || components.port == 443) &&
        components.user == nil && components.password == nil && components.fragment == nil
    }

    public static func approvedBase(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              isApprovedOrigin(components), components.query == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/" else { return nil }
        return canonicalBase
    }

    /// Preserve the normal fallback path and provider token rotation. A corrupted
    /// or unknown config uses the canonical provider rather than leaking account keys.
    public static func lookupURL(configuredBase: String, queryItems: [URLQueryItem]) -> URL? {
        let base = approvedBase(configuredBase) ?? canonicalBase
        guard var components = URLComponents(string: base + "/") else { return nil }
        components.queryItems = queryItems
        guard let url = components.url, isApprovedRequestURL(url) else { return nil }
        return url
    }

    public static func isApprovedRequestURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return isApprovedOrigin(components)
    }
}

/// Separate delegate for the account credential query only. Uses default system
/// certificate evaluation; media/CDN trust and header behavior is not changed here.
final class AllohaAccountCatalogRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let previous = response.url, let next = request.url,
              AllohaAccountCatalogOriginPolicy.isApprovedRequestURL(original),
              AllohaAccountCatalogOriginPolicy.isApprovedRequestURL(previous),
              AllohaAccountCatalogOriginPolicy.isApprovedRequestURL(next) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
