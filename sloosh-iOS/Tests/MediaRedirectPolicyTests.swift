import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct MediaRedirectPolicyTests {
    static func main() {
        let a = URL(string: "https://media-a.invalid/list.m3u8")!
        let aNext = URL(string: "https://MEDIA-a.invalid:443/part.ts")!
        let b = URL(string: "https://media-b.invalid/part.ts")!
        let authFields = ["aUtHoRiZaTiOn", "AuthORIZations", "Accepts-Controls", "Cookie", "Proxy-Authorization", "X-Api-Key", "X-Auth-Token", "X-Unknown-Private"]
        var original = URLRequest(url: a)
        for field in authFields { original.setValue("fixture-only", forHTTPHeaderField: field) }
        original.setValue("bytes=0-8", forHTTPHeaderField: "Range")
        original.setValue("video/*", forHTTPHeaderField: "Accept")
        original.setValue("Fixture-Agent", forHTTPHeaderField: "User-Agent")
        original.setValue("https://player.invalid/private/path?fixture=one", forHTTPHeaderField: "Referer")
        original.setValue("https://player.invalid", forHTTPHeaderField: "Origin")

        var tested = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            guard condition() else { fatalError("MediaRedirectPolicy: " + label) }
            tested += 1
        }
        func redirect(to url: URL, source: URL?, current: URLRequest?, original: URLRequest?, proposed: URLRequest? = nil) -> URLRequest? {
            var new = proposed ?? URLRequest(url: url)
            new.url = url
            return MediaRedirectPolicy.redirectedRequest(new, responseURL: source, currentRequest: current, originalRequest: original)
        }
        func noCredentials(_ request: URLRequest) -> Bool {
            // Check both the raw dictionary and the per-header API. Report only
            // synthetic field names, so failures diagnose Foundation behavior.
            let forbidden = Set(authFields.map { $0.lowercased() })
            let raw = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
            let named = forbidden.intersection(raw)
            let lookedUp = authFields.filter { request.value(forHTTPHeaderField: $0) != nil }
            if !named.isEmpty || !lookedUp.isEmpty {
                FileHandle.standardError.write(Data("Unexpected redirect header names (inventory): \(named.sorted()), (lookup): \(lookedUp.sorted())\n".utf8))
            }
            return named.isEmpty && lookedUp.isEmpty
        }
        func mediaStillWorks(_ request: URLRequest) -> Bool {
            request.value(forHTTPHeaderField: "Range") == "bytes=0-8"
                && request.value(forHTTPHeaderField: "Accept") == "video/*"
                && request.value(forHTTPHeaderField: "User-Agent") == "Fixture-Agent"
        }

        let same = redirect(to: aNext, source: a, current: original, original: original)!
        for field in ["Authorization", "Authorizations", "Accepts-Controls"] {
            check(same.value(forHTTPHeaderField: field) == "fixture-only", "same HTTPS origin retains known stream header: " + field)
        }
        check(same.value(forHTTPHeaderField: "Referer") == original.value(forHTTPHeaderField: "Referer"), "same-origin referrer preserved")
        check(mediaStillWorks(same), "same-origin media headers preserved")

        let cross = redirect(to: b, source: a, current: original, original: original, proposed: original)!
        check(cross.url == b, "public media redirect remains usable")
        check(noCredentials(cross), "cross-origin authorization, cookies, control, and unknown headers removed")
        let allowedCrossNames: Set<String> = ["range", "accept", "user-agent", "accept-encoding", "accept-language", "cache-control", "pragma", "referer", "origin"]
        check((cross.allHTTPHeaderFields ?? [:]).keys.allSatisfy { allowedCrossNames.contains($0.lowercased()) },
              "cross-origin header inventory consists only of the allowed transport and origin fields")
        check(mediaStillWorks(cross), "range/accept/UA preserved")
        check(cross.value(forHTTPHeaderField: "Referer") == "https://player.invalid/", "only referrer origin retained")
        check(cross.value(forHTTPHeaderField: "Origin") == "https://player.invalid", "ordinary origin context retained")

        check(!cross.httpShouldHandleCookies, "origin change disables automatic cookie replay")
        check(same.httpShouldHandleCookies == original.httpShouldHandleCookies, "same-origin retains allowed session cookie policy")
        var head = original
        head.httpMethod = "HEAD"
        head.cachePolicy = .reloadIgnoringLocalCacheData
        head.timeoutInterval = 23.5
        head.networkServiceType = .video
        head.allowsCellularAccess = false
        #if canImport(Darwin)
        head.allowsExpensiveNetworkAccess = false
        head.allowsConstrainedNetworkAccess = false
        #endif
        let headRedirect = redirect(to: b, source: a, current: head, original: head, proposed: head)!
        check(headRedirect.httpMethod == "HEAD" &&
              headRedirect.cachePolicy == head.cachePolicy &&
              headRedirect.timeoutInterval == head.timeoutInterval &&
              headRedirect.networkServiceType == head.networkServiceType &&
              headRedirect.allowsCellularAccess == head.allowsCellularAccess,
              "fresh redirect retains transport settings and original HEAD method")
        #if canImport(Darwin)
        check(headRedirect.allowsExpensiveNetworkAccess == head.allowsExpensiveNetworkAccess &&
              headRedirect.allowsConstrainedNetworkAccess == head.allowsConstrainedNetworkAccess,
              "fresh redirect retains Apple network access settings")
        #endif
        check(noCredentials(headRedirect) && mediaStillWorks(headRedirect), "HEAD redirect still strips private headers")

        let nonDefaultPort = URL(string: "https://media-a.invalid:8443/part.ts")!
        let differentPort = redirect(to: nonDefaultPort, source: a, current: original, original: original, proposed: original)!
        check(differentPort.url == nonDefaultPort && noCredentials(differentPort), "different effective port is a different origin")
        let unapprovedSubdomain = URL(string: "https://cdn.media-a.invalid/part.ts")!
        check(noCredentials(redirect(to: unapprovedSubdomain, source: a, current: original, original: original, proposed: original)!), "subdomain not implicitly authorized")

        let insecure = URL(string: "http://media-a.invalid/part.ts")!
        check(redirect(to: insecure, source: a, current: original, original: original, proposed: original) == nil,
              "HTTPS downgrade is refused even when the redirect URL might contain a signed token")
        var legacyHTTP = original
        legacyHTTP.url = URL(string: "http://legacy.invalid/index.m3u8")!
        let publicHTTP = redirect(to: insecure, source: legacyHTTP.url, current: legacyHTTP, original: legacyHTTP, proposed: legacyHTTP)!
        check(noCredentials(publicHTTP) && mediaStillWorks(publicHTTP), "Legacy HTTP public media redirect strips credentials and retains ordinary transport headers")
        check(publicHTTP.value(forHTTPHeaderField: "Referer") == nil && publicHTTP.value(forHTTPHeaderField: "Origin") == nil,
              "HTTP redirect omits browsing context")
        check(redirect(to: insecure, source: nil, current: legacyHTTP, original: legacyHTTP, proposed: legacyHTTP) == nil,
              "Unknown origin cannot redirect to HTTP")
        var post = original
        post.httpMethod = "POST"
        post.httpBody = Data([1, 2, 3])
        check(redirect(to: b, source: a, current: post, original: post, proposed: post) == nil,
              "Cross-origin 307/308 request body cannot carry private bytes")
        let samePost = redirect(to: aNext, source: a, current: post, original: post, proposed: post)!
        check(samePost.httpMethod == post.httpMethod && samePost.httpBody == post.httpBody,
              "same secure origin preserves the proposed method and body metadata")
        var getWithBody = original
        getWithBody.httpBody = Data([1])
        check(redirect(to: b, source: a, current: getWithBody, original: getWithBody, proposed: getWithBody) == nil,
              "Cross-origin GET with body is refused")
        let signed = URL(string: "https://media-b.invalid/part.ts?fixture-signature=public-target")!
        let signedRedirect = redirect(to: signed, source: a, current: original, original: original, proposed: original)!
        check(signedRedirect.url == signed && noCredentials(signedRedirect),
              "Server-provided signed HTTPS target URL survives without old authorization headers")
        var changed = original
        changed.setValue("current-fixture", forHTTPHeaderField: "Authorization")
        changed.setValue("current-custom-fixture", forHTTPHeaderField: "X-Unknown-Private")
        let currentSame = redirect(to: aNext, source: a, current: changed, original: original, proposed: original)!
        check(currentSame.value(forHTTPHeaderField: "Authorization") == "current-fixture" &&
              currentSame.value(forHTTPHeaderField: "X-Unknown-Private") == "current-custom-fixture",
              "Exact same secure origin keeps current custom header values, not stale original")
        check(currentSame.value(forHTTPHeaderField: "Proxy-Authorization") == nil &&
              currentSame.value(forHTTPHeaderField: "Cookie") == nil,
              "Session owns destination cookies and proxy auth, never manually restore them")

        var currentAtB = cross
        currentAtB.url = b
        let bounced = redirect(to: a, source: b, current: currentAtB, original: original, proposed: original)!
        check(noCredentials(bounced), "bouncing back does not restore original credentials")
        let afterBounce = redirect(to: aNext, source: a, current: bounced, original: original, proposed: original)!
        check(noCredentials(afterBounce), "another same-origin hop cannot resurrect stripped credentials")
        check(!afterBounce.httpShouldHandleCookies, "same-origin hop after a bounce must not re-enable cookies")
        check(noCredentials(redirect(to: b, source: a, current: nil, original: original, proposed: original)!), "missing current request fails closed for credential propagation")
        check(noCredentials(redirect(to: aNext, source: nil, current: original, original: original, proposed: original)!), "unknown response origin fails closed for credential propagation")

        check(redirect(to: URL(string: "file:///fixture.ts")!, source: a, current: original, original: original) == nil, "non-network redirect declined")
        check(redirect(to: URL(string: "https://fixture@media-a.invalid/part.ts")!, source: a, current: original, original: original) == nil, "userinfo destination declined")

        var malformedContext = original
        malformedContext.setValue("https://player.invalid/path?fixture=one", forHTTPHeaderField: "Origin")
        malformedContext.setValue("https://fixture@player.invalid/path", forHTTPHeaderField: "Referer")
        let cleaned = redirect(to: b, source: a, current: malformedContext, original: original, proposed: malformedContext)!
        check(cleaned.value(forHTTPHeaderField: "Origin") == nil && cleaned.value(forHTTPHeaderField: "Referer") == nil, "invalid origin context not forwarded")

        print("MediaRedirectPolicy: \(tested) inert redirect assertions passed; no network or credentials used.")
    }
}
