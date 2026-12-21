import SwiftUI

public struct ChannelPostBubbleContent: View {
    public let post: ChannelPost
    public let isPreview: Bool
    public var isHighlighted: Bool = false
    public var searchHighlightQuery: String? = nil
    public var isSearchActiveMatch: Bool = false
    public var onOpenDetails: ((String) -> Void)? = nil
    public var onPlayDirectly: ((MediaCardPayload) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        post: ChannelPost,
        isPreview: Bool = false,
        isHighlighted: Bool = false,
        searchHighlightQuery: String? = nil,
        isSearchActiveMatch: Bool = false,
        onOpenDetails: ((String) -> Void)? = nil,
        onPlayDirectly: ((MediaCardPayload) -> Void)? = nil
    ) {
        self.post = post
        self.isPreview = isPreview
        self.isHighlighted = isHighlighted
        self.searchHighlightQuery = searchHighlightQuery
        self.isSearchActiveMatch = isSearchActiveMatch
        self.onOpenDetails = onOpenDetails
        self.onPlayDirectly = onPlayDirectly
    }

    private var postBubbleColor: Color {
        colorScheme == .dark
            ? Color(red: 0.145, green: 0.145, blue: 0.16)
            : Color(UIColor.systemBackground)
    }

    public var body: some View {
        Group {
            if let media = post.media {
                VStack(alignment: .leading, spacing: 6) {
                    MediaMessageCardView(
                        media: media,
                        onOpenDetails: { movieId in
                            guard !isPreview else { return }
                            onOpenDetails?(movieId)
                        },
                        onPlayDirectly: { payload in
                            guard !isPreview else { return }
                            onPlayDirectly?(payload)
                        },
                        onOpenTierList: { tierId in
                            guard !isPreview else { return }
                            if let url = DeepLinkManager.makeTierURL(id: tierId) {
                                DeepLinkManager.shared.handleURL(url)
                            }
                        }
                    )
                    if let caption = post.text, !caption.isEmpty {
                        highlightedBodyText(caption)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    if post.isPinned {
                        HStack(spacing: 5) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("Закреплено")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundColor(.primary)
                        .padding(.bottom, 2)
                    }

                    if let text = post.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        highlightedBodyText(text)
                            .font(.body)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundColor(.primary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(postBubbleColor)
                )
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(isHighlighted ? 0.55 : 0), lineWidth: 2)
        )
        .scaleEffect(isHighlighted && !reduceMotion ? 1.02 : 1.0)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.25), value: isHighlighted)
    }

    @ViewBuilder
    private func highlightedBodyText(_ text: String) -> some View {
        if let query = searchHighlightQuery, !query.isEmpty {
            Text(ChatSearchHighlight.attributed(
                text,
                query: query,
                isDark: colorScheme == .dark,
                isActiveMatch: isSearchActiveMatch
            ))
        } else {
            Text(verbatim: text)
        }
    }
}

public struct ChannelPostRowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let post: ChannelPost
    public let isAuthor: Bool
    public let currentUserId: String
    public let contextActions: [MessageContextAction]
    public var isHighlighted: Bool = false
    public var searchHighlightQuery: String? = nil
    public var isSearchActiveMatch: Bool = false

    public var onOpenDetails: ((String) -> Void)? = nil
    public var onPlayDirectly: ((MediaCardPayload) -> Void)? = nil
    public var onToggleReaction: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var activeReactionBgColor: Color {
        colorScheme == .dark
            ? Color(white: 0.34)
            : Color(red: 0.86, green: 0.86, blue: 0.89)
    }

    private var inactiveReactionBgColor: Color {
        colorScheme == .dark
            ? Color(white: 0.17)
            : Color(UIColor.systemBackground)
    }

    public init(
        post: ChannelPost,
        isAuthor: Bool,
        currentUserId: String,
        contextActions: [MessageContextAction] = [],
        isHighlighted: Bool = false,
        searchHighlightQuery: String? = nil,
        isSearchActiveMatch: Bool = false,
        onOpenDetails: ((String) -> Void)? = nil,
        onPlayDirectly: ((MediaCardPayload) -> Void)? = nil,
        onToggleReaction: ((String) -> Void)? = nil
    ) {
        self.post = post
        self.isAuthor = isAuthor
        self.currentUserId = currentUserId
        self.contextActions = contextActions
        self.isHighlighted = isHighlighted
        self.searchHighlightQuery = searchHighlightQuery
        self.isSearchActiveMatch = isSearchActiveMatch
        self.onOpenDetails = onOpenDetails
        self.onPlayDirectly = onPlayDirectly
        self.onToggleReaction = onToggleReaction
    }

    public var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .bottomLeading) {
                    interactiveBubble

                    if let postReactions = post.reactions, !postReactions.isEmpty {
                        reactionsOverlay(postReactions)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.01, anchor: .bottomLeading).combined(with: .opacity))
                    }
                }
                .padding(.bottom, (post.reactions?.isEmpty == false) ? 10 : 0)

                metaRow
            }

            Spacer(minLength: 56)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3.5)
        .onAppear {
            MessengerRepository.shared.recordChannelPostView(channelId: post.channelId, postId: post.id)
        }
    }

    @ViewBuilder
    private var interactiveBubble: some View {
        let content = ChannelPostBubbleContent(
            post: post,
            isPreview: false,
            isHighlighted: isHighlighted,
            searchHighlightQuery: searchHighlightQuery,
            isSearchActiveMatch: isSearchActiveMatch,
            onOpenDetails: onOpenDetails,
            onPlayDirectly: onPlayDirectly
        )

        if post.media == nil {
            content
                .onTapGesture(count: 2) {
                    onToggleReaction?("❤️")
                }
                .nativeMessageContextMenu(
                    myCurrentReaction: post.reactions?[currentUserId],
                    actions: contextActions,
                    previewCornerRadius: 20
                ) { emoji in
                    onToggleReaction?(emoji)
                }
        } else {
            content
                .nativeMessageContextMenu(
                    myCurrentReaction: post.reactions?[currentUserId],
                    actions: contextActions,
                    previewCornerRadius: 18
                ) { emoji in
                    onToggleReaction?(emoji)
                }
        }
    }

    // MARK: - Meta Row

    private var metaRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                Image(systemName: "eye.fill")
                    .font(.system(size: 10))
                Text(formatViews(post.viewsCount ?? 1))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.secondary)

            if post.isEdited == true {
                Text("изм.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Text(formatTimestamp(post.timestampMs))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Reactions Overlay

    @ViewBuilder
    private func reactionsOverlay(_ reactionsDict: [String: String]) -> some View {
        let grouped = Dictionary(grouping: reactionsDict.values, by: { $0 })
            .map { (emoji: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji < $1.emoji }
        HStack(spacing: 4) {
            ForEach(grouped, id: \.emoji) { item in
                let isMyReaction = (reactionsDict[currentUserId] == item.emoji)
                Button {
                    onToggleReaction?(item.emoji)
                } label: {
                    HStack(spacing: 3) {
                        Text(item.emoji)
                            .font(.system(size: 12.5))
                        if item.count > 1 {
                            Text("\(item.count)")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(.primary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(isMyReaction ? activeReactionBgColor : inactiveReactionBgColor)
                    )
                }
                .buttonStyle(PeakPressButtonStyle())
                .transition(reduceMotion ? .opacity : .scale(scale: 0.01, anchor: .center).combined(with: .opacity))
            }
        }
        .offset(y: 11)
        .padding(.horizontal, 8)
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: reactionsDict)
    }

    private func formatViews(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func formatTimestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return Self.timeFormatter.string(from: date)
    }
}
