import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
private final class FakeRoom {
    let url = URL(string: "https://fixture.invalid/chats/test/watch_party.json")!
    var data: Data
    var revision = 0
    var puts = 0
    var gets = 0
    var conflicts = 0
    var beforePut: (() -> Void)?
    var afterGet: (() -> Void)?
    var missingETag = false
    var forceConflict = false
    var reject = false
    init(_ data: Data) { self.data = data }
    func request(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        precondition(req.url == url)
        func reply(_ code: Int, _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!)
        }
        let etag = "\(revision)"
        if req.httpMethod == "GET" {
            precondition(req.value(forHTTPHeaderField: "X-Firebase-ETag") == "true")
            gets += 1
            let result = reply(200, missingETag ? [:] : ["ETag": etag])
            afterGet?()
            return result
        }
        precondition(req.httpMethod == "PUT" && req.value(forHTTPHeaderField: "If-Match") != nil)
        puts += 1
        let hook = beforePut
        beforePut = nil
        hook?()
        if reject { return reply(403) }
        if forceConflict || req.value(forHTTPHeaderField: "If-Match") != "\(revision)" {
            conflicts += 1
            return reply(412)
        }
        data = req.httpBody!
        revision += 1
        return reply(200)
    }
}

@main
struct WatchPartyCloseTests {
    @MainActor static func main() async throws {
        var count = 0
        func check(_ condition: Bool, _ subject: String) {
            precondition(condition, subject)
            count += 1
            print("PASS:", subject)
        }
        func room(_ id: String, host: String = "host") -> WatchPartySession {
            WatchPartySession(id: id, chatId: "chat", hostUid: host, hostName: "Host", guestUid: "guest",
                              mediaId: "test", mediaType: "movie", title: "Test",
                              playback: WatchPartyPlayback(isPlaying: true, positionSec: 123, updatedAtMs: 111,
                                                           lastActionByUid: "host", lastActionByName: "Host",
                                                           actionType: .play, scheduledStartMs: 111, speed: 1.5),
                              updatedAtMs: 100)
        }
        let old = room("old"), new = room("new")
        let intent = WatchPartyCloseIntent(partyId: old.id, hostUid: "host", hostName: "Host", reason: .leave, timestampMs: 200)
        check(WatchPartyClosePolicy.canClose(session: old, localIsHost: true, actor: "host"), "host can close")
        check(!WatchPartyClosePolicy.canClose(session: old, localIsHost: false, actor: "guest"), "guest leave is not shared close")
        check(!WatchPartyClosePolicy.canClose(session: old, localIsHost: true, actor: "guest"), "stale host flag does not grant closure")
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        raw["future"] = ["keep": true]
        let bytes = try JSONSerialization.data(withJSONObject: raw)
        let encoded = try WatchPartyClosePolicy.closedBody(bytes, intent: intent)!
        let closed = try JSONDecoder().decode(WatchPartySession.self, from: encoded)
        check(closed.status == .closed && closed.playback.actionType == .leave && closed.updatedAtMs == 200, "closed room decodes on established contract")
        check(closed.playback.positionSec == 123 && closed.playback.speed == 1.5 && closed.playback.scheduledStartMs == 111,
              "preserves full required playback state")
        check(String(decoding: encoded, as: UTF8.self).contains("\"future\""), "preserves unrecognized fields")
        check(try WatchPartyClosePolicy.closedBody(JSONEncoder().encode(new), intent: intent) == nil, "wrong chat-alias room never modified")
        check(try WatchPartyClosePolicy.closedBody(JSONEncoder().encode(room("old", host: "other")), intent: intent) == nil, "wrong host never modified")
        check(try WatchPartyClosePolicy.closedBody(Data("null".utf8), intent: intent) == nil, "missing mirror not recreated")
        check(try WatchPartyClosePolicy.closedBody(encoded, intent: intent) == nil, "already closed is idempotent")
        let server = FakeRoom(bytes)
        try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { true }, request: server.request)
        check(try server.gets == 1 && server.puts == 1 && JSONDecoder().decode(WatchPartySession.self, from: server.data).status == .closed, "matching conditional close")
        server.data = bytes
        server.beforePut = { server.data = try! JSONEncoder().encode(new); server.revision += 1 }
        let oldPuts = server.puts
        try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { true }, request: server.request)
        check(try server.conflicts == 1 && server.puts == oldPuts + 1 && JSONDecoder().decode(WatchPartySession.self, from: server.data).id == "new",
              "race replaces chat alias; 412 reread protects the new party")
        server.data = bytes
        var current = true
        server.afterGet = { current = false }
        let preAccount = server.puts
        do {
            try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { current }, request: server.request)
            preconditionFailure("stale account accepted")
        } catch is CancellationError {}
        check(server.puts == preAccount, "account changes prevent conditional write")
        server.afterGet = nil
        server.missingETag = true
        do {
            try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { true }, request: server.request)
            preconditionFailure("missing etag accepted")
        } catch {}
        check(server.puts == preAccount, "missing ETag does not fall back to PATCH")
        server.missingETag = false
        server.forceConflict = true
        do {
            try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { true }, request: server.request)
            preconditionFailure("unbounded conflicts")
        } catch {}
        check(server.puts == preAccount + 3, "three bounded conflicts")
        server.forceConflict = false
        server.reject = true
        do {
            try await WatchPartyClosePolicy.close(url: server.url, intent: intent, stillCurrent: { true }, request: server.request)
            preconditionFailure("failed write accepted")
        } catch {}
        check(server.data == bytes, "403 preserves current room")
        print("PASS: \(count) Watch Party closure scenarios")
    }
}
