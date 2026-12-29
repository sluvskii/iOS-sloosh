import Foundation

@main
struct DiagnosticLogPrivacyTests {
    static func main() {
        var passed = 0
        let dummy = "fixture-only-private-value"
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            guard condition() else { fatalError("DiagnosticLogPrivacy: " + label) }
            passed += 1
        }
        let privateMessages = [
            "resolve failed https://example.invalid/path?query=\(dummy)#fragment",
            "incoming sloosh://tier?id=\(dummy)",
            "escaped https:\\/\\/example.invalid/path/\(dummy)",
            "encoded https%3A%2F%2Fexample.invalid%2F\(dummy)",
            "nested https%253a%252f%252fexample.invalid%252f\(dummy)",
            "Authorization: \(dummy)",
            "Bearer \(dummy)",
            "provider Authorizations: \(dummy)",
            "Accepts-Controls: \(dummy)",
            "form refresh_token=\(dummy)",
            "upstream ?auth=\(dummy)"
        ]
        for message in privateMessages {
            let safe = DiagnosticLogPrivacy.message(message)
            check(!safe.contains(dummy) && safe.contains("omitted"), "private payload omitted")
        }
        let ordinaryMessages = [
            "DeepLinkManager: route=movie result=accepted",
            "DeepLinkManager: route=clip result=disabled",
            "[PlayerCheckpoint] build=2848 stage=ready",
            "HlsProxyServer: upstream HTTP 403, refreshing authorization",
            "[AllohaRuntimeResolver] timeout ms=500 edge=true bearer=false auth=true",
            "[DownloadManager] failed category=network code=-1009"
        ]
        for message in ordinaryMessages {
            check(DiagnosticLogPrivacy.message(message) == message, "ordinary labels unchanged")
        }

        let err = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [
            NSLocalizedDescriptionKey: dummy,
            NSURLErrorFailingURLErrorKey: URL(string: "https://example.invalid/\(dummy)")!
        ])
        check(DiagnosticLogPrivacy.errorSummary(err) == "category=network code=-1009", "known error category and code retained; arbitrary userInfo omitted")
        let foreign = NSError(domain: "untrusted.\(dummy)", code: 9, userInfo: [NSLocalizedDescriptionKey: dummy])
        check(DiagnosticLogPrivacy.errorSummary(foreign) == "category=other code=9", "unrecognized domain never echoed")
        check(DiagnosticLogPrivacy.previousPlaybackEvent("2026 file() -> [ClipPlayback] start clip=\(dummy)") == "[ClipPlayback] stage=start", "legacy identifier removed; stage retained")
        check(DiagnosticLogPrivacy.previousPlaybackEvent("time -> [ClipPlayback] failed URL=https://example.invalid/\(dummy)") == "[ClipPlayback] stage=failed", "legacy URL not replayed")
        check(DiagnosticLogPrivacy.previousPlaybackEvent("time -> [ClipPlayback] unknown \(dummy)") == nil, "unknown legacy event not replayed")
        check(DiagnosticLogPrivacy.previousPlaybackEvent("[Previous session] time -> [ClipPlayback] start \(dummy)") == nil, "old replay not replayed again")
        check(DiagnosticLogPrivacy.previousPlaybackEvent("time -> DeepLinkManager: \(dummy)") == nil, "unrelated legacy diagnostic not imported")
        print("DiagnosticLogPrivacy: \(passed) synthetic assertions passed")
    }
}
