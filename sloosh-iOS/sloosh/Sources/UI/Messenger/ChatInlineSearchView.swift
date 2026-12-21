import SwiftUI

// MARK: - Search Query Highlighting

enum ChatSearchHighlight {
    static func attributed(
        _ text: String,
        query: String,
        isDark: Bool,
        isActiveMatch: Bool
    ) -> AttributedString {
        var result = AttributedString(text)
        let term = ChatSearchMatcher.normalizedTerm(query)
        guard !term.isEmpty else { return result }

        let highlightAlpha: Double = isDark
            ? (isActiveMatch ? 0.40 : 0.24)
            : (isActiveMatch ? 0.48 : 0.30)
        let highlightColor = Color(red: 1.0, green: 0.84, blue: 0.22).opacity(highlightAlpha)
        let locale = Locale(identifier: "ru_RU")

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(
                  of: term,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart..<text.endIndex,
                  locale: locale
              ),
              range.upperBound > searchStart {
            if let lower = AttributedString.Index(range.lowerBound, within: result),
               let upper = AttributedString.Index(range.upperBound, within: result) {
                result[lower..<upper].backgroundColor = highlightColor
            }
            searchStart = range.upperBound
        }

        return result
    }
}

// MARK: - Top Native Liquid Glass In-Chat Search Bar

struct ChatInlineSearchBar: View {
    @Binding var query: String
    let isBusy: Bool
    var isFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Group {
                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 18, height: 18)
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 20, height: 20)

                    TextField("Поиск в чате", text: $query)
                        .font(.system(size: 16))
                        .foregroundStyle(.primary)
                        .tint(colorScheme == .dark ? Color.white : Color.black)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused(isFocused)
                        .onSubmit(onSubmit)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)

                    if !query.isEmpty {
                        Button(action: onClear) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Очистить поиск")
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.75).combined(with: .opacity))
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, query.isEmpty ? 14 : 6)
                .frame(height: ChatComposerLayout.controlSize)
                .glassEffect(.regular.interactive(), in: Capsule())

                Button(action: onCancel) {
                    Text("Отмена")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .padding(.horizontal, 14)
                        .frame(height: ChatComposerLayout.controlSize)
                        .contentShape(Capsule())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Capsule())
                .accessibilityLabel("Закрыть поиск")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: query.isEmpty)
        .onAppear {
            isFocused.wrappedValue = true
        }
    }
}

// MARK: - Bottom Match Counter & Step Navigation Bar

struct ChatInlineSearchFooter: View {
    let state: InChatSearchState
    let isSearchFocused: Bool
    let onToggleResultsList: () -> Void
    let onStepOlder: () -> Void
    let onStepNewer: () -> Void
    let onRetry: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if state.term.isEmpty {
            Color.clear
                .frame(height: isSearchFocused ? 0 : 12)
                .allowsHitTesting(false)
        } else {
            HStack(spacing: 8) {
                statusControl
                Spacer(minLength: 8)
                navigationArrows
            }
            .padding(.top, ChatComposerLayout.topSpacing)
            .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isSearchFocused))
            .padding(.bottom, ChatComposerLayout.bottomMargin(focused: isSearchFocused))
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isSearchFocused)
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: state.statusText)
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: state.isShowingResultsList)
        }
    }

    @ViewBuilder
    private var statusControl: some View {
        if !state.hits.isEmpty {
            HStack(spacing: 6) {
                Button(action: onToggleResultsList) {
                    HStack(spacing: 7) {
                        Image(systemName: state.isShowingResultsList ? "bubble.left.and.bubble.right" : "list.bullet")
                            .font(.system(size: 14, weight: .semibold))
                        Text(state.statusText)
                            .font(.system(size: 14, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                        if state.isOffline {
                            Image(systemName: "wifi.slash")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        if state.isLoadingMore || state.isSearching {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .padding(.horizontal, 14)
                    .frame(height: ChatComposerLayout.controlSize)
                    .contentShape(Capsule())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Capsule())
                .accessibilityLabel(state.isShowingResultsList ? "Вернуться к чату" : "Показать список совпадений")

                if state.failed && !state.isSearching && !state.isLoadingMore {
                    Button(action: onRetry) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                            .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.glassPress)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel("Повторить поиск")
                }
            }
        } else {
            HStack(spacing: 8) {
                if state.isSearching {
                    ProgressView()
                        .controlSize(.small)
                } else if state.isOffline {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Text(state.statusText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if state.failed && !state.isSearching {
                    Button(action: onRetry) {
                        Text("Повторить")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: ChatComposerLayout.controlSize)
            .glassEffect(.regular, in: Capsule())
        }
    }

    private var navigationArrows: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onStepOlder) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Circle())
                .disabled(!state.canStepOlder || state.isLoadingMore)
                .accessibilityLabel("Предыдущее совпадение")

                Button(action: onStepNewer) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Circle())
                .disabled(!state.canStepNewer)
                .accessibilityLabel("Следующее совпадение")
            }
        }
    }
}

// MARK: - Inline Search Results Overlay (Inside Chat, No Modal Sheet)

struct ChatInlineSearchResultsOverlay: View {
    let state: InChatSearchState
    let bottomInset: CGFloat
    let background: Color
    let senderInfo: (ChatSearchHit) -> (name: String, avatarSource: String?, fallback: String, isChannel: Bool)
    let onSelectHit: (String) -> Void
    let onLoadMore: () -> Void
    let onRetry: () -> Void

    init(
        state: InChatSearchState,
        peerUser: SlooshUser,
        currentUserId: String,
        bottomInset: CGFloat,
        background: Color,
        onSelectHit: @escaping (String) -> Void,
        onLoadMore: @escaping () -> Void,
        onRetry: @escaping () -> Void
    ) {
        self.state = state
        self.bottomInset = bottomInset
        self.background = background
        self.senderInfo = { hit in
            let isFromMe = hit.senderId == currentUserId
            let currentUser = AuthRepository.shared.currentUser
            return (
                name: isFromMe ? "Вы" : peerUser.displayTitle,
                avatarSource: isFromMe ? currentUser?.photoURL : peerUser.avatarUrl,
                fallback: isFromMe ? (currentUser?.displayTitle ?? "Я") : peerUser.displayTitle,
                isChannel: false
            )
        }
        self.onSelectHit = onSelectHit
        self.onLoadMore = onLoadMore
        self.onRetry = onRetry
    }

    init(
        state: InChatSearchState,
        channel: ChannelModel,
        bottomInset: CGFloat,
        background: Color,
        onSelectHit: @escaping (String) -> Void,
        onLoadMore: @escaping () -> Void,
        onRetry: @escaping () -> Void
    ) {
        self.state = state
        self.bottomInset = bottomInset
        self.background = background
        self.senderInfo = { _ in
            (
                name: channel.name,
                avatarSource: channel.avatarUrl,
                fallback: channel.name,
                isChannel: true
            )
        }
        self.onSelectHit = onSelectHit
        self.onLoadMore = onLoadMore
        self.onRetry = onRetry
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(state.hits) { hit in
                    let isActive = state.activeHit?.id == hit.id
                    Button {
                        onSelectHit(hit.id)
                    } label: {
                        rowContent(hit: hit, isActive: isActive)
                    }
                    .buttonStyle(.plain)

                    Divider()
                        .padding(.leading, 64)
                }

                if state.isLoadingMore {
                    ProgressView("Поиск в истории…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                } else if state.failed {
                    Button(action: onRetry) {
                        Label("История загружена частично · Повторить", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .padding(.vertical, 14)
                } else if state.cursor != nil {
                    Button(action: onLoadMore) {
                        Text("Искать дальше")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .glassForeground()
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.glassPress)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .padding(.vertical, 14)
                }
            }
            .padding(.bottom, bottomInset + 12)
        }
        .background(background)
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func rowContent(hit: ChatSearchHit, isActive: Bool) -> some View {
        let sender = senderInfo(hit)

        return HStack(alignment: .top, spacing: 12) {
            SlooshAvatarView(
                avatarSource: sender.avatarSource,
                fallbackText: sender.fallback,
                size: 36,
                isChannel: sender.isChannel,
                showOnline: false
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(sender.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(formatDate(hit.timestampMs))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if hit.isMediaOnly {
                        Image(systemName: "film")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(ChatSearchHighlight.attributed(
                        hit.text,
                        query: state.term,
                        isDark: colorScheme == .dark,
                        isActiveMatch: isActive
                    ))
                    .font(.system(size: 14.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if isActive {
                Circle()
                    .fill(Color.primary)
                    .frame(width: 6, height: 6)
                    .padding(.top, 8)
                    .accessibilityLabel("Текущее совпадение")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(isActive ? Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05) : Color.clear)
        .contentShape(Rectangle())
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM"
        return formatter
    }()

    private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM yyyy"
        return formatter
    }()

    private func formatDate(_ timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000.0)
        let calendar = Calendar.current
        let now = Date()
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        }
        if calendar.isDateInYesterday(date) {
            return "Вчера"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return Self.shortDateFormatter.string(from: date)
        }
        return Self.fullDateFormatter.string(from: date)
    }
}
