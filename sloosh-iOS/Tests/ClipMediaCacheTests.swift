import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct ClipMediaCacheTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ClipMediaCache(directory: root, budget: 255)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let now = Date()
        let url = URL(string: "https://example.org/a/seg-1.ts?token=private")!
        func response(_ code: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                            headerFields: headers.merging(["Content-Length":"160"]) { v, _ in v })!
        }
        let invalid = await cache.lookup("../" + a)
        precondition(invalid == nil)
        let first = await cache.lookup(a)!
        precondition(first.data == nil)
        let data = Data(repeating: 47, count: 160)
        for rejected in [response(404), response(206), response(206, ["Content-Range":"bytes 1-160/161"]),
                         response(200, ["Content-Length":"0"]), response(200, ["Content-Length":"999999999"]),
                         response(200, ["Cache-Control":"no-store"]), response(200, ["Cache-Control":"private, no-cache"]),
                         response(200, ["Cache-Control":"max-age=3", "Age":"4"]),
                         response(200, ["Content-Type":"text/html"])] {
            precondition(ClipSegmentCapture(ticket: first.ticket, response: rejected) == nil)
        }
        var capture = ClipSegmentCapture(ticket: first.ticket, response: response(206, ["Content-Range":"bytes 0-159/160"]))!
        precondition(capture.append(data.prefix(80)) && capture.complete == nil)
        precondition(capture.append(data.suffix(80)) && capture.complete == data)
        precondition(!capture.append(Data([0])))
        let success = response(200, ["Cache-Control":"private, max-age=60", "Age":"5"])
        precondition(ClipMediaCache.lifetime(success, limit: 3600) == 55)
        await cache.store(data, ticket: first.ticket, lifetime: 55, now: now)
        let second = ClipMediaCache(directory: root, budget: 255)
        let hit = await second.lookup(a, now: now.addingTimeInterval(54))
        let miss = await second.lookup(b)
        precondition(hit?.data == data && miss?.data == nil)
        let expired = await second.lookup(a, now: now.addingTimeInterval(56))
        precondition(expired?.data == nil)

        await cache.store(data, ticket: first.ticket, lifetime: 300)
        try Data("9999999999 160\ntruncated".utf8).write(to: root.appendingPathComponent(a))
        let corrupt = await cache.lookup(a)
        precondition(corrupt?.data == nil)
        await cache.store(data, ticket: first.ticket, lifetime: 300)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2)], ofItemAtPath: root.appendingPathComponent(a).path)
        let newer = await cache.lookup(b)!
        await cache.store(data, ticket: newer.ticket, lifetime: 300)
        let evicted = await cache.lookup(a)
        let kept = await cache.lookup(b)
        precondition(evicted?.data == nil && kept?.data == data)

        let playlist = Data("#EXTM3U\n#EXT-X-ENDLIST".utf8)
        await cache.rememberPlaylist(playlist, response: success, key: "session")
        let inMemory = await cache.playlist("session")
        let otherSession = await cache.playlist("different")
        let relaunch = await second.playlist("session")
        precondition(inMemory?.0 == playlist && otherSession == nil && relaunch == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(files == [b])
        await cache.clear()
        await cache.store(data, ticket: newer.ticket, lifetime: 300)
        let stale = await cache.lookup(b)
        let cleared = await cache.playlist("session")
        precondition(stale?.data == nil && cleared == nil)
        print("Moment cache replay, bounds, expiration, partial responses, corruption and clearing passed.")
    }
}
