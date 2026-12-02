import SwiftUI
import UIKit
import AVKit
import MediaPlayer
import TipKit

// MARK: - Верхняя панель: [X] [PiP] [AirPlay]    [Логотип / Сезон]      [WatchParty] [Ножницы] [Замок]

struct TopBarView: View {
    @ObservedObject var vm: PlayerViewModel
    let onDismiss: () -> Void
    @Binding var isInteracting: Bool
    var onInteraction: (() -> Void)? = nil

    @Namespace private var leftGlassNS
    @Namespace private var rightGlassNS

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                // Логотип проекта или название фильма строго по центру на оси кнопок (высота 44)
                PlayerCenterLogoView(
                    logoUrl: vm.displayLogoUrl,
                    fallbackTitle: vm.fallbackTitle
                )
                .equatable()
                .frame(height: 44)
                .padding(.horizontal, 168)
                .allowsHitTesting(false)

                // Левая и правая группы в собственных GlassEffectContainer для нативного Liquid Glass слипания
                HStack(alignment: .center, spacing: 8) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            closeButton
                            if AVPictureInPictureController.isPictureInPictureSupported() {
                                pipButton
                            }
                            airPlayButton
                        }
                    }

                    Spacer()

                    GlassEffectContainer(spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            TopBarWatchPartyButton(vm: vm, glassNamespace: rightGlassNS)
                            clipButton
                            lockButton
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 44)

            // Кнопка выбора сезона и серии (только для сериалов) — изолирована через Equatable
            if !vm.isMovie, let season = vm.currentSeason, let episode = vm.currentEpisode {
                PlayerEpisodeMenuButton(
                    seasons: vm.sortedSeasonSummaries,
                    currentSeason: season,
                    currentEpisode: episode,
                    onSelectEpisode: { s, e in
                        vm.selectEpisode(season: s, episode: e)
                    },
                    onInteraction: onInteraction
                )
                .equatable()
            }
        }
    }

    // MARK: - Отдельная кнопка «Закрыть»

    private var closeButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onDismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("close", in: leftGlassNS)
        .accessibilityLabel("Закрыть плеер")
    }

    // MARK: - Картинка в картинке (PiP)

    private var pipButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            vm.togglePiP()
            onInteraction?()
        } label: {
            Image(systemName: vm.isPiPActive ? "pip.exit" : "pip.enter")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .glassForeground()
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("pip", in: leftGlassNS)
        .accessibilityLabel(vm.isPiPActive ? "Выйти из режима картинка в картинке" : "Картинка в картинке")
    }

    // MARK: - AirPlay (системная кнопка Apple в индивидуальной Liquid Glass сфере)

    private var airPlayButton: some View {
        AirPlayButton()
            .frame(width: 44, height: 44)
            .colorMultiply(.white.opacity(0.9))
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
            .glassEffectID("airplay", in: leftGlassNS)
            .accessibilityLabel("AirPlay")
    }

    // MARK: - Создать момент (вырезать клип)

    private var clipButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                vm.enterClipMode()
            }
        } label: {
            Image(systemName: "scissors")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("clip", in: rightGlassNS)
        .accessibilityLabel("Создать момент")
    }

    // MARK: - Блокировка интерфейса

    private var lockButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.easeInOut(duration: 0.22)) {
                vm.isInterfaceLocked = true
            }
        } label: {
            Image(systemName: "lock.open.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("lock", in: rightGlassNS)
        .accessibilityLabel("Заблокировать экран")
    }
}

// MARK: - Изолированные Equatable сабвью TopBar

private struct PlayerCenterLogoView: View, Equatable {
    let logoUrl: URL?
    let fallbackTitle: String

    var body: some View {
        Group {
            if let logoUrl {
                AsyncCachedImage(url: logoUrl) {
                    fallbackTextView
                } content: { image in
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 36)
                        .shadow(color: .black.opacity(0.5), radius: 4, x: 0, y: 2)
                } fallback: {
                    fallbackTextView
                }
            } else {
                fallbackTextView
            }
        }
        .frame(maxWidth: 240)
    }

    private var fallbackTextView: some View {
        Text(fallbackTitle)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
    }
}

private struct PlayerEpisodeMenuButton: View, Equatable {
    let seasons: [PlayerSeasonSummary]
    let currentSeason: Int
    let currentEpisode: Int
    let onSelectEpisode: (Int, Int) -> Void
    var onInteraction: (() -> Void)? = nil

    static func == (lhs: PlayerEpisodeMenuButton, rhs: PlayerEpisodeMenuButton) -> Bool {
        lhs.currentSeason == rhs.currentSeason &&
        lhs.currentEpisode == rhs.currentEpisode &&
        lhs.seasons == rhs.seasons
    }

    var body: some View {
        if !seasons.isEmpty {
            Menu {
                if seasons.count > 1 {
                    ForEach(seasons, id: \.season) { s in
                        Menu {
                            Picker("Серии", selection: Binding(
                                get: { (currentSeason == s.season) ? currentEpisode : -1 },
                                set: { ep in
                                    if ep >= 0 {
                                        onSelectEpisode(s.season, ep)
                                    }
                                    onInteraction?()
                                }
                            )) {
                                ForEach(s.episodes, id: \.self) { ep in
                                    Text("Серия \(ep)").tag(ep)
                                }
                            }
                        } label: {
                            if currentSeason == s.season {
                                Label("Сезон \(s.season)", systemImage: "checkmark")
                            } else {
                                Text("Сезон \(s.season)")
                            }
                        }
                    }
                } else if let singleSeason = seasons.first {
                    Picker("Серии", selection: Binding(
                        get: { currentEpisode },
                        set: { ep in
                            if ep >= 0 {
                                onSelectEpisode(singleSeason.season, ep)
                            }
                            onInteraction?()
                        }
                    )) {
                        ForEach(singleSeason.episodes, id: \.self) { ep in
                            Text("Серия \(ep)").tag(ep)
                        }
                    }
                }
            } label: {
                buttonContent(isInteractive: true)
            }
            .buttonStyle(.glassPress)
            .menuOrder(.priority)
            .accessibilityLabel("Выбор серии: \(currentSeason) сезон, \(currentEpisode) серия")
        } else {
            buttonContent(isInteractive: false)
                .accessibilityLabel("\(currentSeason) сезон, \(currentEpisode) серия")
        }
    }

    private func buttonContent(isInteractive: Bool) -> some View {
        HStack(spacing: 4.5) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .glassForeground()

            Text("\(currentSeason) сезон, \(currentEpisode) серия")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .glassForeground()
                .lineLimit(1)

            if isInteractive {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                    .glassForeground()
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

private struct TopBarWatchPartyButton: View {
    let vm: PlayerViewModel
    let glassNamespace: Namespace.ID
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared
    @State private var showFriendPicker = false

    var body: some View {
        if watchPartyRepo.isConnected, let peer = watchPartyRepo.peerUser {
            Menu {
                Section {
                    Text("Совместный просмотр")
                    if watchPartyRepo.activeSession?.guestUid != nil {
                        Label("Подключён: \(peer.displayTitle)", systemImage: "checkmark.circle.fill")
                    } else {
                        Label("Ожидание: \(peer.displayTitle)", systemImage: "clock")
                    }
                }
                Button(role: .destructive) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    watchPartyRepo.leaveSession()
                } label: {
                    Label("Завершить просмотр", systemImage: "xmark.circle")
                }
            } label: {
                HStack(spacing: 0) {
                    Image(systemName: "shareplay")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.green)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())

                    SlooshAvatarView(user: peer, size: 28, showOnline: true)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.18), lineWidth: 1)
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 2)
                .frame(height: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(.glassPress)
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectID("watchParty", in: glassNamespace)
            .accessibilityLabel("Управление совместным просмотром: \(peer.displayTitle)")
        } else {
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showFriendPicker = true
            } label: {
                Image(systemName: "shareplay")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .glassForeground()
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.glassPress)
            .glassEffect(.regular.interactive(), in: .circle)
            .glassEffectID("watchParty", in: glassNamespace)
            .accessibilityLabel("Смотреть вместе")
            .sheet(isPresented: $showFriendPicker) {
                WatchPartyFriendPickerSheet { friend in
                    let mediaId = vm.rootMediaKey ?? vm.fallbackTitle
                    Task {
                        _ = await watchPartyRepo.createSession(
                            mediaId: mediaId,
                            mediaType: vm.isMovie ? "movie" : "tv",
                            title: vm.fallbackTitle,
                            posterUrl: vm.posterUrl,
                            season: vm.currentSeason,
                            episode: vm.currentEpisode,
                            translationId: nil,
                            translationName: vm.currentTranslationName,
                            streamSource: vm.streamSource == .source2 ? "source2" : "source1",
                            currentPosition: vm.currentTime,
                            isPlaying: vm.isPlaying,
                            invitee: friend
                        )
                    }
                }
            }
        }
    }
}

// MARK: - AirPlay — нативная кнопка Apple

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = UIColor.systemBlue
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
