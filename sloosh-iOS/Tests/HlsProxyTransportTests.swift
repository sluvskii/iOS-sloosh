import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Hold a playlist fetch in flight without making any network requests.
private final class PendingPlaylist: URLProtocol {
    static let started = DispatchSemaphore(value: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.started.signal() }
    override func stopLoading() {}
}

@main
struct HlsProxyTransportTests {
    static func makeTransport() -> HlsProxyTransport {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingPlaylist.self]
        config.timeoutIntervalForResource = 10
        return HlsProxyTransport(primary: URLSession(configuration: config),
                                 fallback: URLSession(configuration: config))
    }

    static func main() async {
        let body = Data("0123456789".utf8)
        for (request, status, expectedRange, expectedBody) in [
            (nil as String?, "200", "", "0123456789"),
            ("bytes=0-", "206", "0-9/10", "0123456789"),
            ("bytes=0-1", "206", "0-1/10", "01"),
            ("bytes=5-", "206", "5-9/10", "56789"),
            ("bytes=-4", "206", "6-9/10", "6789"),
            ("bytes=8-9223372036854775807", "206", "8-9/10", "89"),
            ("bytes=7-5", "416", "*/10", ""),
            ("bytes=10-", "416", "*/10", "")
        ] {
            let payload = InspectedAudioResponse.payload(body, range: request)
            let parts = String(decoding: payload, as: UTF8.self).components(separatedBy: "\r\n\r\n")
            precondition(parts.count == 2 && parts[0].hasPrefix("HTTP/1.1 \(status) "))
            precondition(parts[0].contains("Content-Length: \(expectedBody.count)\r\n"))
            precondition(expectedRange.isEmpty || parts[0].contains("Content-Range: bytes \(expectedRange)\r\n"))
            precondition(parts[1] == expectedBody)
        }

        let request = URLRequest(url: URL(string: "https://example.invalid/clip")!)
        let transport = makeTransport()
        let otherClip = makeTransport()
        for fallback in [false, true] {
            guard let task = transport.segmentTask(for: request, fallback: fallback) else {
                fatalError("Missing open session")
            }
            task.cancel()
        }

        let playlist = Task.detached { try await transport.data(for: request) }
        precondition(PendingPlaylist.started.wait(timeout: .now() + 5) == .success)
        transport.close()
        transport.close()
        precondition(!transport.isOpen && otherClip.isOpen)
        otherClip.close()

        // A direct-edge timeout used to create a failover task here, after
        // finishClip had invalidated the session. Test both retry routes.
        for fallback in [true, false] {
            precondition(transport.segmentTask(for: request, fallback: fallback) == nil)
            do {
                _ = try await transport.data(for: request, fallback: fallback)
                fatalError("Started a playlist retry on a closed clip")
            } catch {
                precondition((error as? URLError)?.code == .cancelled)
            }
        }
        precondition(transport.probeTask(for: request, completion: { _, _, _ in }) == nil)
        do {
            _ = try await playlist.value
            fatalError("Pending playlist was not cancelled")
        } catch {
            precondition((error as? URLError)?.code == .cancelled)
        }

        for _ in 0..<12 {
            let clip = makeTransport()
            DispatchQueue.concurrentPerform(iterations: 64) { index in
                if index == 16 || index == 40 {
                    clip.close()
                } else {
                    clip.segmentTask(for: request, fallback: index.isMultiple(of: 2))?.cancel()
                }
            }
            precondition(!clip.isOpen)
        }
        print("HLS transport shutdown and late retry tests passed")
    }
}
