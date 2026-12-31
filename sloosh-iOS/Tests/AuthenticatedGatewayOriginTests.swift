import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct AuthenticatedGatewayOriginTests {
    final class RedirectResult: @unchecked Sendable {
        var handled = false
        var request: URLRequest?
    }

    static func main() {
        typealias Policy = MoviesApiTrustedOriginPolicy
        let main = "https://api.slooshapp.ru"
        let worker = "https://api.sloosh.workers.dev"
        let vercel = "https://api-sloosh.vercel.app"
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            precondition(condition, label)
            checks += 1
        }
        for host in [main, worker, vercel] {
            check(Policy.canonicalBaseURL(host) == host, "Approved gateway remains valid")
            check(Policy.canonicalBaseURL(" \(host.uppercased()):443/ ") == host, "Approved URL canonicalized")
            check(Policy.isTrustedAPIRequest(URL(string: "\(host)/api/v1/search?q=fixture")!), "Real API paths allowed")
        }
        for hostile in [
            "http://api.slooshapp.ru", "http://127.0.0.1:3000", "https://api.slooshapp.ru.evil.invalid",
            "https://api.slooshapp.ru@evil.invalid", "https://evil.invalid@api.slooshapp.ru",
            "https://api.slooshapp.ru:444", "https://api.slooshapp.ru/path", "https://api.slooshapp.ru?x=1",
            "https://api.slooshapp.ru#x", "https://api.slooshapp.ru.", "https://api-sloosh.evil.vercel.app",
            "https://custom.slooshapp.ru", "ftp://api.slooshapp.ru", "wss://api.slooshapp.ru", "file:///tmp/fixture"
        ] { check(Policy.canonicalBaseURL(hostile) == nil, "Unapproved base rejected: \(hostile)") }
        for hostile in [
            "http://api.slooshapp.ru/api/v1/search", "https://api.slooshapp.ru.evil.invalid/x",
            "https://evil.invalid@api.slooshapp.ru/x", "https://api.slooshapp.ru:444/x", "https://evil.invalid/x"
        ] { check(!Policy.isTrustedAPIRequest(URL(string: hostile)!), "Unapproved Bearer target rejected") }
        check(Policy.authenticatedCandidateBaseURLs(primary: main, fallbacks: ["http://evil.invalid", worker, "\(worker):443/", vercel, main], isOffline: false) == [main, worker, vercel], "Legacy healthy ordered fallback preserved, invalid dropped")
        check(Policy.authenticatedCandidateBaseURLs(primary: worker, fallbacks: [vercel], isOffline: false) == [worker, main, vercel], "Approved active Worker retains preference")
        check(Policy.authenticatedCandidateBaseURLs(primary: "https://evil.invalid", fallbacks: [worker, "https://unknown.invalid"], isOffline: false) == [main, worker], "Poisoned cached primary uses known default")
        check(Policy.authenticatedCandidateBaseURLs(primary: "https://evil.invalid", fallbacks: [worker], isOffline: true) == [main], "Offline retains trusted default without fallback delay")

        let origin = URL(string: main + "/api/v1/media")!
        let same = URL(string: main + ":443/api/v2/media?q=fixture")!
        check(Policy.allowsAuthenticatedRedirect(from: origin, to: same), "Same HTTPS origin with default port allowed")
        for external in [worker + "/api/v1/media", "http://api.slooshapp.ru/api/v1/media", main + ":444/api/v1/media", "https://evil.invalid/api/v1/media", "https://other@api.slooshapp.ru/api/v1/media", "wss://api.slooshapp.ru/ws"] {
            check(!Policy.allowsAuthenticatedRedirect(from: origin, to: URL(string: external)!), "Cross-origin credential redirects denied")
        }
        // Call the actual delegate with inert tasks; no task ever resumes or transmits.
        let delegate = MoviesApiBearerRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var original = URLRequest(url: origin)
        original.setValue("Bearer synthetic-fixture", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: original)
        defer { task.cancel() }
        let response = HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: nil)!
        for (destination, allowed) in [(same, true), (URL(string: worker+"/x")!, false), (URL(string: "https://evil.invalid/x")!, false), (URL(string: "http://api.slooshapp.ru/x")!, false)] {
            // Construct a redirect request with an explicit synthetic inherited header.
            // Foundation may clear headers when mutating URLRequest.url across origins.
            var candidate = URLRequest(url: destination)
            candidate.setValue("Bearer synthetic-fixture", forHTTPHeaderField: "Authorization")
            check(candidate.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-fixture", "Synthetic inherited header is present before delegate")
            let result = RedirectResult()
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: candidate) { request in
                result.handled = true
                result.request = request
            }
            check(result.handled, "Redirect delegate completes synchronously")
            check((result.request != nil) == allowed, "Actual delegate enforces checked destination")
            if allowed { check(result.request?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-fixture", "Same-origin request preserved") }
        }
        let poisonedPrevious = HTTPURLResponse(url: URL(string: "https://evil.invalid/x")!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let result = RedirectResult()
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: poisonedPrevious, newRequest: original) { request in
            result.handled = true
            result.request = request
        }
        check(result.handled && result.request == nil, "Previous untrusted hop cannot chain into a valid origin")

        typealias WS = SlooshRealtimeURLPolicy
        check(WS.webSocketURL(fromApiBaseString: main)?.absoluteString == "wss://api.slooshapp.ru/ws", "Known VPS WSS unchanged")
        check(WS.webSocketURL(fromApiBaseString: "http://127.0.0.1:3000/")?.absoluteString == "ws://127.0.0.1:3000/ws", "Existing explicit loopback development preserved")
        for hostile in [worker, vercel, "http://api.slooshapp.ru", "ws://evil.invalid", "https://evil.invalid", "wss://api.slooshapp.ru.evil.invalid", "https://someone@api.slooshapp.ru", "https://api.slooshapp.ru:444", main+"?a=1", main+"/injected", "http://localhost.evil.invalid:3000"] {
            check(WS.webSocketURL(fromApiBaseString: hostile) == nil, "Unapproved remote WS target rejected")
        }
        print("PASS \(checks) authenticated gateway origin / actual delegate checks")
    }
}
