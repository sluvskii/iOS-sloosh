import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let suiteName = "fixture." + UUID().uuidString
private let testStore = UserDefaults(suiteName: suiteName)!

@MainActor
final class FakeHTTP {
    static let shared = FakeHTTP()
    var requests: [URLRequest] = []
    var respond: (URLRequest) -> (Int, Data) = { _ in (403, Data()) }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        precondition(request.url?.host == "fixture.invalid")
        requests.append(request)
        let (status, data) = respond(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: nil, headerFields: ["ETag": "\"fixture\""])!)
    }
}

final class SlooshRealtimeClient {
    static let shared = SlooshRealtimeClient()
    // @events
}
final class NetworkMonitor {
    static let shared = NetworkMonitor()
    var isConnected = false
}
final class AuthRepository {
    static let shared = AuthRepository()
    var currentUser: UserProfile?
    func ensureFreshToken() async -> String? { "test-only" }
}
struct DeliveryEvents {
    func send(_ event: (chatId: String, messageId: String, status: MessageDeliveryStatus)) {}
}
// @chatEvent
final class RelayEvents {
    var events: [SlooshRealtimeChatEvent] = []
    func send(_ event: SlooshRealtimeChatEvent) { events.append(event) }
}

@MainActor
final class RepositoryFixture {
    var conversations: [ChatConversation] = []
    var subscribedChannels: [ChannelModel] = []
    var publicChannels: [ChannelModel] = []
    var activeChatId: String?
    var listGeneration = 0
    let messageDeliveryPublisher = DeliveryEvents()
    let realtimeChatEventPublisher = RelayEvents()
    func saveSubscribedChannelsToDisk(_ rows: [ChannelModel], userId: String? = nil) {}
    func savePublicChannelsToDisk(_ rows: [ChannelModel]) {}
    func getLocalKnownUsers() -> [String: SlooshUser] { [:] }
    func fetchConversations() async {}
    func makeURL(path: String, token: String? = nil) -> URL? { URL(string: "https://fixture.invalid/\(path).json") }
    func makeURL(path: String) async -> URL? { makeURL(path: path, token: nil) }
    // @methods
    func restore() { loadDeletedMessageIds(); loadOutboxFromDisk() }
    func checkRelay(_ event: SlooshRealtimeChatEvent, account: String = "a") async {
        await confirmRealtimeDeletion(event, account: account, generation: listGeneration)
    }
    func flush() { diskPersistenceQueue.sync {} }
    func finishReaction() async { for task in reactionWrites.values { await task.value } }
    func finishReading() async {
        while markedReadMessageIdsByChat.values.contains(where: { !$0.isEmpty }) { await Task.yield() }
    }
}

@main
struct Scenarios {
    @MainActor static func main() async throws {
        defer { testStore.removePersistentDomain(forName: suiteName) }
        let http = FakeHTTP.shared
        AuthRepository.shared.currentUser = UserProfile(id: "a", displayName: "A", isAnonymous: false)
        let peer = SlooshUser(id: "b", displayName: "B")
        let repository = RepositoryFixture()
        let msg = ChatMessage(id: "msg_1", senderId: "a", receiverId: "b", text: "test")
        repository.saveMessagesToDisk([msg], chatId: "a_b")
        for code in [403, 503, 200] {
            http.respond = { _ in (code, Data()) }
            let success = await repository.deleteMessage(chatId: "a_b", messageId: msg.id, peerUser: peer)
            precondition(success == (code == 200))
            precondition(repository.loadMessagesFromDisk(chatId: "a_b").isEmpty == success)
        }
        precondition(http.requests.count == 3 && http.requests.allSatisfy {
            $0.url?.path == "/chats/a_b/messages/msg_1.json" && $0.httpMethod == "DELETE"
        })
        repository.flush()
        print("PASS repository deletion on partial cache, 403/503/200, exactly one row path")

        // An authenticated peer's relay is not durable authorization. Verify the
        // exact row, avoid persistent global tombstones and reject stale callbacks.
        let relay = RepositoryFixture()
        let truth = ChatMessage(id: "relay_target", senderId: "b", receiverId: "a", text: "canonical", timestampMs: 200)
        let priorRow = ChatMessage(id: "relay_prior", senderId: "b", receiverId: "a", text: "previous", timestampMs: 100)
        let unrelated = ChatMessage(id: truth.id, senderId: "c", receiverId: "a", text: "other conversation", timestampMs: 300)
        relay.saveMessagesToDisk([priorRow, truth], chatId: "a_b")
        relay.saveMessagesToDisk([unrelated], chatId: "a_c")
        relay.conversations = [.init(chatId: "a_b", peerUser: peer, lastMessageText: "canonical", unreadCount: 2, updatedAtMs: 200)]
        func deleteEvent(id: String, chat: String = "a_b", sender: String = "b", recipient: String = "a") -> SlooshRealtimeChatEvent {
            SlooshRealtimeChatEvent(chatId: chat, senderUid: sender, peerUid: recipient, action: "delete", messageId: id,
                                    messageDict: nil, reactions: nil, emoji: nil, readUpToMs: nil,
                                    conversationPreview: "forged preview", serverNowMs: 0)
        }
        let event = deleteEvent(id: truth.id)
        let original = try JSONEncoder().encode(truth)
        let preRelay = http.requests.count
        http.respond = { (req: URLRequest) in
            precondition(req.url?.path == "/chats/a_b/messages/relay_target.json")
            return (200, original)
        }
        await relay.checkRelay(event)
        precondition(relay.loadMessagesFromDisk(chatId: "a_b") == [priorRow, truth] && relay.realtimeChatEventPublisher.events.isEmpty)
        precondition(http.requests.count == preRelay + 2 && !relay.isMessageDeletedLocally(truth.id, chatId: "a_b"))
        print("PASS forged or premature delete cannot erase an existing canonical row")
        let beforeInvalid = http.requests.count
        await relay.checkRelay(deleteEvent(id: truth.id, chat: "a_c"))
        await relay.checkRelay(deleteEvent(id: "not-cached"))
        await relay.checkRelay(deleteEvent(id: "bad/path"))
        precondition(http.requests.count == beforeInvalid && !relay.isMessageDeletedLocally("not-cached"))
        print("PASS mismatched chat/path and uncached ID issue no lookup or tombstone")
        for (code, payload) in [(403, Data("null".utf8)), (503, Data()), (200, Data()), (200, Data("\"null\"".utf8))] {
            http.respond = { _ in (code, payload) }
            await relay.checkRelay(event)
            precondition(relay.loadMessagesFromDisk(chatId: "a_b") == [priorRow, truth] && relay.realtimeChatEventPublisher.events.isEmpty)
        }
        print("PASS non-200, partial body and JSON string null do not erase or emit UI event")
        // A legacy sender can announce before persistence is visible; one retry allows it.
        var attempts = 0
        http.respond = { request in
            precondition(request.httpMethod == nil || request.httpMethod == "GET")
            attempts += 1
            return (200, attempts == 1 ? original : Data("null".utf8))
        }
        await relay.checkRelay(event)
        precondition(attempts == 2 && relay.loadMessagesFromDisk(chatId: "a_b") == [priorRow])
        precondition(relay.realtimeChatEventPublisher.events.count == 1 && relay.conversations[0].lastMessageText == "previous")
        precondition(relay.loadMessagesFromDisk(chatId: "a_c") == [unrelated] && !relay.isMessageDeletedLocally(truth.id))
        precondition(relay.isMessageDeletedLocally(truth.id, chatId: "a_b"))
        relay.flush()
        let restoredRelay = RepositoryFixture()
        restoredRelay.restore()
        restoredRelay.saveMessagesToDisk([priorRow, truth], chatId: "a_b") // delayed stale row
        precondition(restoredRelay.loadMessagesFromDisk(chatId: "a_b") == [priorRow])
        precondition(restoredRelay.loadMessagesFromDisk(chatId: "a_c") == [unrelated])
        print("PASS legacy late confirmed deletion removes exactly one chat row; durable scoped tombstone blocks stale resurrection only there")
        let raced = ChatMessage(id: "race", senderId: "b", receiverId: "a", text: "old", timestampMs: 400)
        let replaced = ChatMessage(id: "race", senderId: "b", receiverId: "a", text: "new", timestampMs: 500)
        relay.saveMessagesToDisk([raced], chatId: "a_b")
        http.respond = { _ in
            relay.saveMessagesToDisk([replaced], chatId: "a_b")
            return (200, Data("null".utf8))
        }
        await relay.checkRelay(deleteEvent(id: raced.id))
        precondition(relay.loadMessagesFromDisk(chatId: "a_b") == [replaced] && !relay.isMessageDeletedLocally(raced.id, chatId: "a_b"))
        print("PASS delayed null cannot delete a replaced local row")
        http.respond = { _ in
            AuthRepository.shared.currentUser = UserProfile(id: "c", displayName: "C", isAnonymous: false)
            relay.listGeneration += 1
            return (200, Data("null".utf8))
        }
        await relay.checkRelay(deleteEvent(id: raced.id))
        AuthRepository.shared.currentUser = UserProfile(id: "a", displayName: "A", isAnonymous: false)
        precondition(relay.loadMessagesFromDisk(chatId: "a_b") == [replaced] && !relay.isMessageDeletedLocally(raced.id, chatId: "a_b"))
        print("PASS late account-generation change cannot delete or persist tombstone")
        var pendingRelay = ChatMessage(id: "unsent", senderId: "a", receiverId: "b", text: "draft")
        pendingRelay.deliveryStatus = .sending
        relay.saveMessagesToDisk([pendingRelay], chatId: "a_b")
        let pendingRequests = http.requests.count
        await relay.checkRelay(deleteEvent(id: pendingRelay.id))
        precondition(http.requests.count == pendingRequests && relay.loadMessagesFromDisk(chatId: "a_b") == [pendingRelay])
        print("PASS unsent local row is not erased by a relay")
        relay.saveMessagesToDisk([], chatId: "a_b")
        relay.flush()

        let film = MediaCardPayload(mediaId: "movie", type: "movie", title: "Тест")
        let source = ChatMessage(senderId: "a", receiverId: "b", type: .media, text: "подпись", media: film)
        var server: [String: Data] = [:]
        var increments = 0
        http.respond = { request in
            let path = request.url!.path
            if request.httpMethod == "GET" { return (200, server[path] ?? Data("null".utf8)) }
            precondition(path == "/.json" && request.httpMethod == "PATCH")
            let update = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let key = update.keys.first { $0.hasPrefix("chats/") }!
            let data = try! JSONSerialization.data(withJSONObject: update[key]!)
            let row = try! JSONDecoder().decode(ChatMessage.self, from: data)
            precondition(row.text == "подпись" && row.media == film && row.deliveryStatus == .sent)
            precondition(update["user_chats/\(row.receiverId)/a_b/unreadCount"] != nil)
            precondition(server["/\(key).json"] == nil)
            server["/\(key).json"] = data
            increments += 1
            return (increments == 1 ? 503 : 200, Data()) // First ack lost after successful commit.
        }
        var expected: [String: Set<String>] = [:]
        for cycle in 0..<20 {
            for (sender, recipient) in [("a", "b"), ("b", "a")] {
                AuthRepository.shared.currentUser = UserProfile(id: sender, displayName: sender, isAnonymous: false)
                let destination = SlooshUser(id: recipient, displayName: recipient)
                NetworkMonitor.shared.isConnected = false
                let before = RepositoryFixture()
                before.restore()
                let queued = before.forwardMessage(source, fromAuthorName: "Автор", toPeerUsers: [destination])
                let id = queued[recipient]!
                expected[sender, default: []].insert(id)
                let cancel = ChatMessage(id: "cancel_\(cycle)", senderId: sender, receiverId: recipient, text: "cancel")
                precondition(before.sendMessage(toPeerUser: destination, message: cancel))
                precondition(before.cancelQueuedMessage(chatId: "a_b", id: cancel.id))
                await Task.yield()
                before.flush()
                let after = RepositoryFixture()
                after.restore()
                precondition(after.isMessageInOutbox(chatId: "a_b", messageId: id))
                NetworkMonitor.shared.isConnected = true
                await after.drainOutboxQueue()
                await after.drainOutboxQueue()
                after.flush()
                let rows = after.loadMessagesFromDisk(chatId: "a_b")
                precondition(rows.count == cycle + 1 && Set(rows.map(\.id)) == expected[sender])
                precondition(rows.allSatisfy { $0.deliveryStatus == .sent && $0.senderId == sender && $0.media == film })
                precondition(!after.isMessageInOutbox(chatId: "a_b", messageId: id))
            }
        }
        precondition(increments == 40 && server.count == 40)
        print("PASS 40 offline queue/recreate/drain cycles, two accounts, cancel, film + caption, lost ack")

        AuthRepository.shared.currentUser = UserProfile(id: "a", displayName: "A", isAnonymous: false)
        let post = ChannelPost(id: "post_1", channelId: "c", authorId: "a", text: "подпись", media: film)
        var confirmed = false
        http.respond = { request in
            if request.httpMethod == "PATCH" && ["/channels/c.json","/public_channels/c.json"].contains(request.url!.path) { return (200,Data()) }
            precondition(request.url!.path == "/channel_posts/c/post_1.json")
            if request.httpMethod == "GET" { return (200, Data("null".utf8)) }
            precondition(request.value(forHTTPHeaderField: "if-match") == "\"fixture\"")
            return (confirmed ? 200 : 503, Data())
        }
        let failed = await repository.publishChannelPost(post)
        precondition(failed == nil && repository.loadChannelPostsFromDisk(channelId: "c").isEmpty)
        confirmed = true
        let sent = await repository.publishChannelPost(post)
        precondition(sent == post && repository.loadChannelPostsFromDisk(channelId: "c") == [post])
        http.respond = { _ in (403, Data()) }
        let rejected = await repository.deleteChannelPost(channelId: "c", postId: post.id)
        precondition(!rejected && repository.loadChannelPostsFromDisk(channelId: "c") == [post])
        print("PASS channel publish failure, confirmed retry, rejected delete")
        for code in [503, 200] {
            http.respond = { request in
                switch request.url!.path {
                case "/channel_posts/c.json": return (200, Data("null".utf8))
                case "/channel_posts/c/post_1.json": return (code, Data("null".utf8))
                default: fatalError("Unexpected mirror access")
                }
            }
            let page = await repository.channelPage(channelId: "c", query: .latest)
            precondition(page?.isEmpty == true)
            precondition(repository.loadChannelPostsFromDisk(channelId: "c").isEmpty == (code == 200))
        }
        print("PASS missing post survives an unavailable exact check, confirmed null removes it")

        let first = ChatMessage(id: "msg_0001", senderId: "b", receiverId: "a", text: "1", timestampMs: 1)
        let second = ChatMessage(id: "msg_0002", senderId: "b", receiverId: "a", text: "2", timestampMs: 2)
        repository.activeChatId = "a_b"
        repository.saveMessagesToDisk([first], chatId: "a_b")
        repository.conversations = [.init(chatId: "a_b", peerUser: peer, lastMessageText: "1", unreadCount: 1, updatedAtMs: 1)]
        http.respond = { request in
            switch request.httpMethod {
            case "PATCH":
                let flags = try! JSONDecoder().decode([String: Bool].self, from: request.httpBody!)
                precondition(flags == ["msg_0001/isRead": true])
                return (200, Data())
            case "GET": return (200, Data(#"{"updatedAtMs":1,"unreadCount":1}"#.utf8))
            case "PUT":
                precondition(request.value(forHTTPHeaderField: "if-match") == "\"fixture\"")
                repository.saveMessagesToDisk([first, second], chatId: "a_b")
                repository.conversations = [.init(chatId: "a_b", peerUser: peer, lastMessageText: "2", unreadCount: 2, updatedAtMs: 2)]
                return (412, Data())
            default: fatalError()
            }
        }
        repository.markMessagesAsRead(chatId: "a_b", peerUserId: "b", displayed: [first.id])
        await repository.finishReading()
        precondition(repository.conversations[0].unreadCount == 2)
        precondition(repository.loadMessagesFromDisk(chatId: "a_b").last?.isRead != true)
        print("PASS late read conflicts with concurrent incoming write without clearing badge")

        var outcomes: [Bool] = []
        http.respond = { request in
            precondition(request.url!.path.hasSuffix("/msg_0001/reactions/a.json"))
            return (200, Data())
        }
        for emoji in ["👍", "🔥", "❤️"] {
            repository.setReaction(conversation: "a_b", id: first.id, channel: false, desired: emoji) { outcomes.append($0) }
        }
        await repository.finishReaction()
        precondition(outcomes == [true] && repository.loadMessagesFromDisk(chatId: "a_b").first?.reactions?["a"] == "❤️")
        http.respond = { _ in (403, Data()) }
        repository.setReaction(conversation: "a_b", id: first.id, channel: false, desired: nil) { outcomes.append($0) }
        await repository.finishReaction()
        precondition(outcomes == [true, false] && repository.loadMessagesFromDisk(chatId: "a_b").first?.reactions?["a"] == "❤️")
        print("PASS last reaction wins and failed removal reports failure")

        let history = (0..<10000).map { ChatMessage(id: String(format: "msg_%05d", $0), senderId: "b",
            receiverId: "a", text: "text", timestampMs: Int64($0)) }
        var end = 9801
        var pages = 0
        http.respond = { request in
            precondition(request.url!.path == "/chats/a_b/messages.json")
            let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let args = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value!) })
            precondition(args["orderBy"] == "\"$key\"")
            let last = args["endAt"].map { String($0.dropFirst().dropLast()) }
            let limit = Int(args["limitToLast"]!)!
            precondition(limit == 60 || limit == 61)
            let slice = history.prefix(end).prefix { item in last.map { item.id <= $0 } ?? true }.suffix(limit)
            pages += 1
            return (200, try! JSONEncoder().encode(Dictionary(uniqueKeysWithValues: slice.map { ($0.id, $0) })))
        }
        repository.saveMessagesToDisk([], chatId: "a_b")
        let initial = await repository.refreshMessages(chatId: "a_b")
        precondition(initial && pages == 1 && repository.loadMessagesFromDisk(chatId: "a_b").count == 60)
        end = 10000
        let reconnected = await repository.refreshMessages(chatId: "a_b")
        let recovered = repository.loadMessagesFromDisk(chatId: "a_b")
        precondition(reconnected && recovered.map(\.id) == history.suffix(259).map(\.id))
        let page = await repository.messagePage(chatId: "a_b", query: .before(history[81].id))
        precondition(page?.last?.id == history[81].id)
        precondition(repository.loadMessagesFromDisk(chatId: "a_b").last?.id == history.last?.id)
        repository.flush()
        let cold = RepositoryFixture()
        precondition(cold.recentMessages(chatId: "a_b").count == 60)
        precondition(cold.loadMessagesFromDisk(chatId: "a_b").count == 320)
        print("PASS production paging queries, reconnect gap of 199, old quote, 60 cached rows without truncation")
        http.respond = { request in
            precondition(request.httpMethod == "DELETE" && request.url?.path == "/user_chats/a/a_b.json")
            return (200, Data())
        }
        let hidden = await repository.hideConversation(chatId: "a_b", peerUserId: "b")
        precondition(hidden && !repository.loadMessagesFromDisk(chatId: "a_b").isEmpty)
        http.respond = { request in
            precondition(request.httpMethod == "PATCH" && request.url?.path == "/.json")
            let changes = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(Set(changes.keys) == ["user_chats/a/a_b", "user_chats/b/a_b", "chats/a_b"])
            precondition(changes.values.allSatisfy { $0 is NSNull })
            return (403, Data())
        }
        let deleted = await repository.deleteConfirmedConversation(chatId: "a_b", peerUserId: "b")
        precondition(!deleted && !repository.loadMessagesFromDisk(chatId: "a_b").isEmpty)
        repository.flush()
        print("PASS hide targets only own index, rejected conversation deletion preserves history")
    }
}
