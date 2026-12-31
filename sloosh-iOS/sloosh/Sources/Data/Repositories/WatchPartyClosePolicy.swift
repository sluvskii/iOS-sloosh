import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Keep the existing room schema and WebSocket semantics. Only the host's local
// leave closes the shared room; a guest leave or a remote closure ends the local
// observation, not an unrelated current chat alias.
struct WatchPartyCloseIntent {
    let partyId: String
    let hostUid: String
    let hostName: String
    let reason: WatchPartyActionType
    let timestampMs: Int64
}

enum WatchPartyClosePolicy {
    static func canClose(session: WatchPartySession, localIsHost: Bool, actor: String) -> Bool {
        localIsHost && !actor.isEmpty && session.hostUid == actor
    }

    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 260 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    // nil means absent, already closed or a different room/host.
    static func closedBody(_ bytes: Data, intent: WatchPartyCloseIntent) throws -> Data? {
        let value = try JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])
        if value is NSNull { return nil }
        guard var raw = value as? [String: Any] else { throw ClosureError.invalidSnapshot }
        guard raw["id"] as? String == intent.partyId,
              raw["hostUid"] as? String == intent.hostUid else { return nil }
        guard raw["status"] as? String != WatchPartyStatus.closed.rawValue else { return nil }
        let room = try JSONDecoder().decode(WatchPartySession.self, from: bytes)
        guard var playback = raw["playback"] as? [String: Any] else { throw ClosureError.invalidSnapshot }
        // PATCH with only three nested playback fields replaced a complete
        // playback object, making the closed room undecodable for old clients.
        raw["status"] = WatchPartyStatus.closed.rawValue
        raw["updatedAtMs"] = max(room.updatedAtMs, intent.timestampMs)
        playback["actionType"] = intent.reason.rawValue
        playback["lastActionByUid"] = intent.hostUid
        playback["lastActionByName"] = intent.hostName
        raw["playback"] = playback
        let body = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
        _ = try JSONDecoder().decode(WatchPartySession.self, from: body)
        return body
    }

    private enum ClosureError: Error { case invalidSnapshot, invalidResponse, missingETag, conflictLimit }

    @MainActor
    static func close(
        url: URL, intent: WatchPartyCloseIntent,
        stillCurrent: () -> Bool,
        request: (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws {
        for _ in 0..<3 {
            guard stillCurrent(), !Task.isCancelled else { throw CancellationError() }
            var get = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            get.httpMethod = "GET"
            get.setValue("true", forHTTPHeaderField: "X-Firebase-ETag")
            let (bytes, response) = try await request(get)
            guard stillCurrent(), !Task.isCancelled else { throw CancellationError() }
            guard response.statusCode == 200 else { throw ClosureError.invalidResponse }
            guard let body = try closedBody(bytes, intent: intent) else { return }
            guard let etag = response.value(forHTTPHeaderField: "ETag"), !etag.isEmpty, etag != "*" else {
                throw ClosureError.missingETag
            }
            var put = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            put.httpMethod = "PUT"
            put.setValue(etag, forHTTPHeaderField: "If-Match")
            put.setValue("application/json", forHTTPHeaderField: "Content-Type")
            put.httpBody = body
            guard stillCurrent(), !Task.isCancelled else { throw CancellationError() }
            let (_, result) = try await request(put)
            guard stillCurrent(), !Task.isCancelled else { throw CancellationError() }
            if result.statusCode == 412 { continue }
            guard result.statusCode == 200 else { throw ClosureError.invalidResponse }
            return
        }
        throw ClosureError.conflictLimit
    }
}
