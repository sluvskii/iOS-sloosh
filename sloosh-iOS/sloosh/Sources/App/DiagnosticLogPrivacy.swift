import Foundation

/// Defence in depth for the persistent diagnostic writer. Call sites should
/// still log fixed operation/result labels, numeric status/code and counts, not
/// arbitrary URLs, identifiers, upstream messages or credentials.
enum DiagnosticLogPrivacy {
    private static let privateMarkers = [
        "://", ":\\/\\/", "%3a%2f%2f", "%253a%252f%252f", "\\u003a\\u002f\\u002f",
        "bearer ", "authorization:", "authorizations:", "accepts-controls:",
        "refresh_token=", "access_token=", "id_token=", "password=", "?auth=", "&auth="
    ]

    static func message(_ text: String) -> String {
        let lower = text.lowercased()
        guard privateMarkers.contains(where: { lower.contains($0) }) else { return text }
        // Discard the whole free-form payload instead of guessing where a URL,
        // credential or encoded value ends. The writer keeps its time and source
        // location, and the audited call sites supply specific operation labels.
        return "[DiagnosticPrivacy] message omitted (private data marker)"
    }

    static func errorSummary(_ error: Error) -> String {
        let value = error as NSError
        let category: String
        switch value.domain {
        case NSURLErrorDomain: category = "network"
        case NSCocoaErrorDomain: category = "cocoa"
        case NSPOSIXErrorDomain: category = "posix"
        case NSOSStatusErrorDomain: category = "osstatus"
        case "AVFoundationErrorDomain": category = "media"
        case "WKErrorDomain": category = "web"
        case "SlooshCore": category = "app"
        default: category = "other"
        }
        // Never use arbitrary domain text, localizedDescription or userInfo.
        return "category=\(category) code=\(value.code)"
    }

    /// Imported diagnostics from an older interrupted session may predate the
    /// privacy policy. Retain the sequence of recognized playback stages only.
    static func previousPlaybackEvent(_ line: String) -> String? {
        guard !line.contains("[Previous session]"),
              let marker = line.range(of: " -> [ClipPlayback] ") else { return nil }
        let event = line[marker.upperBound...]
        let stages: [(String, String)] = [
            ("holding frame", "holding"), ("restored frame", "restored"),
            ("start ", "start"), ("resolving ", "resolving"),
            ("resolved ", "resolved"), ("exhausted sources", "exhausted"),
            ("route unavailable", "unavailable"), ("positioned ", "positioned"),
            ("recovery ", "recovery"), ("prewarm ", "prewarm"),
            ("failed ", "failed"), ("position failed", "position-failed"),
            ("playing ", "playing"), ("playlist hit", "playlist-hit")
        ]
        guard let stage = stages.first(where: { event.hasPrefix($0.0) }) else { return nil }
        return "[ClipPlayback] stage=\(stage.1)"
    }
}
