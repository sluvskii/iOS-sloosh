import SwiftUI

struct ConversationSearchView: View {
    enum Source {
        case chat(String)
        case channel(String)

        var title: String {
            switch self {
            case .chat: "Поиск в чате"
            case .channel: "Поиск в канале"
            }
        }
    }

    private struct Hit: Identifiable {
        let id: String
        let timestampMs: Int64
        let text: String
        init(_ row: ChatMessage) {
            id = row.id
            timestampMs = row.timestampMs
            text = [row.media?.title, row.watchParty?.title, row.text].compactMap { $0 }.joined(separator: "\n")
        }
        init(_ row: ChannelPost) {
            id = row.id
            timestampMs = row.timestampMs
            text = [row.media?.title, row.text].compactMap { $0 }.joined(separator: "\n")
        }
    }

    let source: Source
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Hit] = []
    @State private var cursor: String?
    @State private var busy = false
    @State private var failed = false
    @State private var generation = 0
    private let repo = MessengerRepository.shared

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                ForEach(results) { message in
                    Button { choose(message.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: message.text).lineLimit(4)
                            Text(Date(timeIntervalSince1970: Double(message.timestampMs) / 1000), style: .date)
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if busy { ProgressView("Поиск в переписке…") }
                else if failed {
                    Text(NetworkMonitor.shared.isConnected ? "История загружена частично" : "Нет сети · Поиск в кэше")
                    Button("Повторить") { generation += 1 }
                } else if cursor != nil {
                    Button("Искать дальше") { generation += 1 }
                } else if !term.isEmpty && results.isEmpty { Text("Совпадений нет") }
            }
            .navigationTitle(source.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Текст или название фильма")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .task(id: "\(generation):\(term)") {
                await search(term)
            }
        }
    }

    @State private var previous = ""

    private func page(_ query: HistoryQuery) async -> [Hit]? {
        switch source {
        case .chat(let id):
            return await repo.messagePage(chatId: id, query: query, cache: false)?.map(Hit.init)
        case .channel(let id):
            return await repo.channelPage(channelId: id, query: query, cache: false)?.map(Hit.init)
        }
    }

    private func search(_ requested: String) async {
        if previous != requested {
            previous = requested
            results = []
            cursor = nil
        }
        failed = false
        busy = !requested.isEmpty
        guard busy else { return }
        defer { if !Task.isCancelled { busy = false } }
        do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
        let owner = AuthRepository.shared.currentUser?.id
        var seen = Set(results.map(\.id))
        func include(_ rows: [Hit]) {
            for row in rows.reversed() where seen.insert(row.id).inserted && row.text.localizedStandardContains(requested) {
                results.append(row)
            }
        }
        if cursor == nil {
            switch source {
            case .chat(let id):
                let rows = repo.loadMessagesFromDisk(chatId: id)
                include(rows.filter { !NetworkMonitor.shared.isConnected || $0.deliveryStatus == .sending || $0.deliveryStatus == .failed }.map(Hit.init))
            case .channel(let id):
                if !NetworkMonitor.shared.isConnected { include(repo.loadChannelPostsFromDisk(channelId: id).map(Hit.init)) }
            }
        }
        let start = results.count
        repeat {
            let query = cursor.map(HistoryQuery.before) ?? .latest
            let rows = await page(query)
            guard !Task.isCancelled, owner == AuthRepository.shared.currentUser?.id else { return }
            guard let rows else { failed = true; return }
            include(rows)
            let next = rows.first?.id
            let full = rows.count >= HistoryQuery.size + (cursor == nil ? 0 : 1)
            cursor = full && next != cursor ? next : nil
        } while cursor != nil && results.count - start < 25
    }
}
