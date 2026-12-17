import SwiftUI

struct WatchPartySwipeRoomSheet: View {
    let presentation: WatchPartySwipePresentation

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared
    @ObservedObject private var realtimeClient = SlooshRealtimeClient.shared
    @ObservedObject private var presenceService = UserPresenceService.shared

    @State private var selectedCategory: WatchPartySwipeCategory
    @State private var dragOffset: CGSize = .zero
    @State private var locallyVotedIds = Set<String>()
    @State private var isStartingPlayback = false
    @State private var didStartOrJoin = false
    @State private var committingCardId: String? = nil
    @State private var swipeEpoch = 0

    init(presentation: WatchPartySwipePresentation) {
        self.presentation = presentation
        self._selectedCategory = State(initialValue: presentation.category)
    }

    private var session: WatchPartySwipeSession? {
        guard let current = watchPartyRepo.activeSwipeSession else { return nil }
        if let targetPartyId = presentation.partyId, !targetPartyId.isEmpty {
            return current.partyId == targetPartyId ? current : nil
        }
        return current
    }

    private var remainingCards: [WatchPartySwipeCard] {
        guard let session else { return [] }
        return session.deck.filter { !locallyVotedIds.contains($0.id) }
    }

    private var peerTitle: String {
        presentation.peerUser?.displayTitle ?? "друг"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if let matched = session?.matchedMedia, session?.isMatched == true {
                    matchedView(card: matched)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if let session {
                    VStack(spacing: 14) {
                        headerRow(session: session)
                        categoryBar(session: session)

                        Spacer(minLength: 4)

                        if let topCard = remainingCards.first {
                            cardDeckArea(topCard: topCard, nextCard: remainingCards.dropFirst().first, partyId: session.partyId)
                        } else {
                            exhaustedDeckView(partyId: session.partyId)
                        }

                        Spacer(minLength: 6)

                        if let topCard = remainingCards.first {
                            actionButtons(for: topCard, partyId: session.partyId)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                } else {
                    loadingOrOfflineView
                }
            }
            .navigationTitle("Выбор фильма вдвоём")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        SlooshHaptics.selection()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Закрыть")
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .task {
            if let peerId = presentation.peerUser?.id, !peerId.isEmpty {
                presenceService.subscribe(uids: [peerId])
            }
            syncLocalStateFromSession(session)
            startOrJoinIfNeeded()
        }
        .onChange(of: session) { _, updated in
            syncLocalStateFromSession(updated)
        }
        .onChange(of: realtimeClient.isConnected) { _, connected in
            if connected,
               session == nil,
               let partyId = presentation.partyId,
               !partyId.isEmpty,
               watchPartyRepo.swipeRoomClosedMessage == nil {
                watchPartyRepo.joinSwipeRoom(partyId: partyId)
            }
        }
        .onDisappear {
            if !watchPartyRepo.isLaunchingMatchedSwipeParty {
                watchPartyRepo.clearSwipeRoomState(partyId: presentation.partyId ?? session?.partyId)
            }
        }
    }

    private func syncLocalStateFromSession(_ s: WatchPartySwipeSession?) {
        guard let s else { return }
        if let cat = WatchPartySwipeCategory(rawValue: s.category), cat != selectedCategory {
            selectedCategory = cat
        }
        guard let myUid = AuthRepository.shared.currentUser?.id, !myUid.isEmpty else { return }
        let votedByMe = s.votes.compactMap { (mediaId, voters) in
            voters[myUid] != nil ? mediaId : nil
        }
        if votedByMe.isEmpty {
            if s.votes.isEmpty && (!locallyVotedIds.isEmpty || committingCardId != nil || dragOffset != .zero) {
                swipeEpoch += 1
                committingCardId = nil
                dragOffset = .zero
                locallyVotedIds.removeAll()
            }
        } else {
            locallyVotedIds.formUnion(votedByMe)
        }
    }

    private func startOrJoinIfNeeded() {
        guard !didStartOrJoin else { return }
        didStartOrJoin = true
        if let partyId = presentation.partyId, !partyId.isEmpty {
            watchPartyRepo.joinSwipeRoom(partyId: partyId)
        } else if let peer = presentation.peerUser {
            watchPartyRepo.startSwipeRoom(with: peer, category: selectedCategory)
        }
    }

    // MARK: - Header & Categories

    private func headerRow(session: WatchPartySwipeSession) -> some View {
        HStack(spacing: 10) {
            if let peer = presentation.peerUser {
                let peerOnline = presenceService.getCachedPresence(userId: peer.id)?.isOnline ?? peer.isCurrentlyOnline
                SlooshAvatarView(
                    avatarSource: peer.avatarUrl,
                    fallbackText: peerTitle,
                    size: 32,
                    accentColor: .primary,
                    isChannel: false,
                    showOnline: true,
                    isOnline: peerOnline
                )
            } else {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .glassEffect(.regular, in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("С кем: \(peerTitle)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                if watchPartyRepo.swipePeerVotedCount > 0 {
                    Text("\(peerTitle) оценил(а): \(watchPartyRepo.swipePeerVotedCount)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.green.opacity(0.9))
                } else {
                    Text(session.participantUids.count >= 2 ? "Оба в комнате" : "Ожидание подключения")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.white.opacity(0.62))
                }
            }

            Spacer()

            Text("\(min(locallyVotedIds.count + 1, session.deck.count))/\(session.deck.count)")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassEffect(.regular, in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func categoryBar(session: WatchPartySwipeSession) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(WatchPartySwipeCategory.allCases) { cat in
                    let isSelected = selectedCategory == cat
                    Button {
                        guard selectedCategory != cat else { return }
                        SlooshHaptics.selection()
                        selectedCategory = cat
                        swipeEpoch += 1
                        committingCardId = nil
                        dragOffset = .zero
                        locallyVotedIds.removeAll()
                        watchPartyRepo.resetSwipeRoom(partyId: session.partyId, category: cat)
                    } label: {
                        Text(cat.russianTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background {
                                if isSelected {
                                    Capsule().fill(Color.white)
                                } else {
                                    Color.clear.glassEffect(.regular.interactive(), in: Capsule())
                                }
                            }
                    }
                    .buttonStyle(.glassPress)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Swipe Card Deck

    private func cardDeckArea(topCard: WatchPartySwipeCard, nextCard: WatchPartySwipeCard?, partyId: String) -> some View {
        ZStack {
            if let nextCard {
                swipeCardView(card: nextCard, isInteractive: false)
                    .scaleEffect(0.94)
                    .offset(y: 12)
                    .opacity(0.55)
            }

            swipeCardView(card: topCard, isInteractive: true)
                .offset(x: dragOffset.width, y: dragOffset.height * 0.25)
                .rotationEffect(reduceMotion ? .zero : .degrees(Double(dragOffset.width) / 24.0))
                .overlay(alignment: .topLeading) {
                    if dragOffset.width > 36 {
                        Text("СМОТРИМ")
                            .font(.system(size: 16, weight: .heavy))
                            .foregroundStyle(Color.green)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .padding(18)
                            .opacity(min(1.0, Double(dragOffset.width - 36) / 70.0))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if dragOffset.width < -36 {
                        Text("ПРОПУСК")
                            .font(.system(size: 16, weight: .heavy))
                            .foregroundStyle(Color.red)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .padding(18)
                            .opacity(min(1.0, Double(-dragOffset.width - 36) / 70.0))
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { val in
                            dragOffset = val.translation
                        }
                        .onEnded { val in
                            let threshold: CGFloat = 105
                            if val.translation.width > threshold {
                                commitVote(card: topCard, partyId: partyId, liked: true)
                            } else if val.translation.width < -threshold {
                                commitVote(card: topCard, partyId: partyId, liked: false)
                            } else {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
                                    dragOffset = .zero
                                }
                            }
                        }
                )
        }
        .frame(maxWidth: 370)
        .frame(height: 440)
    }

    private var swipeCardShade: some View {
        LinearGradient(
            colors: [.clear, .black.opacity(0.35), .black.opacity(0.92)],
            startPoint: .center,
            endPoint: .bottom
        )
    }

    private func swipeCardView(card: WatchPartySwipeCard, isInteractive: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            if let urlStr = card.posterUrl ?? card.backdropUrl, let url = URL(string: urlStr) {
                AsyncCachedImage(
                    url: url,
                    maxPixelSize: 960,
                    revealStyle: .vignetteMaterialize(cornerRadius: 24)
                ) {
                    PosterShimmerPlaceholder(cornerRadius: 24, seed: url.absoluteString)
                        .overlay { PosterLoadingCaptionShade(cornerRadius: 24) }
                } content: { image in
                    Color.clear
                        .overlay { Image(uiImage: image).resizable().scaledToFill() }
                        .clipped()
                        .overlay(swipeCardShade)
                } fallback: {
                    Rectangle().fill(Color.white.opacity(0.08))
                        .overlay {
                            Image(systemName: "film")
                                .font(.system(size: 36))
                                .foregroundStyle(.white.opacity(0.4))
                        }
                        .overlay(swipeCardShade)
                }
            } else {
                Rectangle().fill(Color.white.opacity(0.08))
                    .overlay(swipeCardShade)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(card.mediaType == "tv" ? "Сериал" : "Фильм")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())

                    if let year = card.year {
                        Text(String(year))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }

                    if let rating = card.rating, rating > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.yellow)
                            Text(String(format: "%.1f", rating))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .glassEffect(.regular, in: Capsule())
                    }
                }

                Text(card.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                if let genres = card.genres, !genres.isEmpty {
                    Text(genres.prefix(3).joined(separator: " · "))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                }

                if let overview = card.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2)
                }
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(isInteractive ? .regular.interactive() : .regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 22, x: 0, y: 12)
    }

    private func actionButtons(for card: WatchPartySwipeCard, partyId: String) -> some View {
        HStack(spacing: 32) {
            Button {
                commitVote(card: card, partyId: partyId, liked: false)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.red)
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.glassPress)
            .accessibilityLabel("Пропустить")

            Button {
                commitVote(card: card, partyId: partyId, liked: true)
            } label: {
                Image(systemName: "heart.fill")
                    .font(.system(size: 25, weight: .bold))
                    .foregroundStyle(Color.green)
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.glassPress)
            .accessibilityLabel("Хочу посмотреть")
        }
        .padding(.bottom, 4)
    }

    private func commitVote(card: WatchPartySwipeCard, partyId: String, liked: Bool) {
        guard committingCardId == nil, !locallyVotedIds.contains(card.id) else { return }
        committingCardId = card.id
        if liked {
            SlooshHaptics.like()
        } else {
            SlooshHaptics.selection()
        }
        let targetX: CGFloat = liked ? 440 : -440
        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
            dragOffset = CGSize(width: targetX, height: 24)
        }
        let epoch = swipeEpoch
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 170_000_000)
            guard swipeEpoch == epoch else { return }
            dragOffset = .zero
            committingCardId = nil
            locallyVotedIds.insert(card.id)
            watchPartyRepo.voteSwipeCard(partyId: partyId, mediaId: card.id, liked: liked)
        }
    }

    // MARK: - Match & Secondary States

    private func matchedView(card: WatchPartySwipeCard) -> some View {
        VStack(spacing: 22) {
            Spacer()

            VStack(spacing: 8) {
                Label("Совпадение!", systemImage: "sparkles.tv")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.green)

                Text("Вы оба выбрали этот тайтл")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
            }

            swipeCardView(card: card, isInteractive: false)
                .frame(width: 240, height: 340)

            let busy = isStartingPlayback || watchPartyRepo.isLaunchingMatchedSwipeParty
            Button {
                guard !busy else { return }
                SlooshHaptics.action()
                isStartingPlayback = true
                Task { @MainActor in
                    await watchPartyRepo.launchMatchedWatchParty(card: card, peer: presentation.peerUser)
                    isStartingPlayback = false
                }
            } label: {
                HStack(spacing: 10) {
                    if busy {
                        ProgressView()
                            .tint(.black)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 15, weight: .bold))
                    }
                    Text(busy ? "Запуск просмотра..." : "Включить вместе")
                        .font(.system(size: 16, weight: .bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: 280)
                .frame(height: 52)
                .background(Capsule().fill(Color.white))
            }
            .buttonStyle(.glassPress)
            .disabled(busy)

            if let partyId = session?.partyId {
                Button("Выбрать ещё") {
                    SlooshHaptics.selection()
                    swipeEpoch += 1
                    committingCardId = nil
                    dragOffset = .zero
                    locallyVotedIds.removeAll()
                    watchPartyRepo.resetSwipeRoom(partyId: partyId, category: selectedCategory)
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
            }

            Spacer()
        }
        .padding(24)
    }

    private func exhaustedDeckView(partyId: String) -> some View {
        AppEmptyStateView(
            icon: "film.stack",
            title: session?.deck.isEmpty == true ? "Нет карточек в этой категории" : "Список просмотрен",
            description: "Обновите список или смените категорию.",
            style: .compact,
            action: .init(label: "Обновить список", handler: {
                SlooshHaptics.action()
                swipeEpoch += 1
                committingCardId = nil
                dragOffset = .zero
                locallyVotedIds.removeAll()
                watchPartyRepo.resetSwipeRoom(partyId: partyId, category: selectedCategory)
            })
        )
    }

    private var loadingOrOfflineView: some View {
        VStack(spacing: 16) {
            if let closedMsg = watchPartyRepo.swipeRoomClosedMessage {
                AppEmptyStateView(
                    icon: "door.left.hand.closed",
                    title: "Комната закрыта",
                    description: closedMsg,
                    style: .compact,
                    action: .init(label: "Закрыть", handler: {
                        SlooshHaptics.selection()
                        dismiss()
                    })
                )
            } else if !NetworkMonitor.shared.isConnected || !realtimeClient.isConnected {
                AppEmptyStateView(
                    icon: "wifi.exclamationmark",
                    title: "Подключение к комнате",
                    description: "Для совместного выбора нужен стабильный канал с сервером.",
                    style: .compact,
                    action: .init(label: "Повторить", handler: {
                        SlooshHaptics.action()
                        realtimeClient.connectIfNeeded()
                        didStartOrJoin = false
                        startOrJoinIfNeeded()
                    })
                )
            } else {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.15)
                Text("Загружаем фильмы...")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}
