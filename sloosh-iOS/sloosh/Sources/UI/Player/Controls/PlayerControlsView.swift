import SwiftUI

// MARK: - Полный слой контролов плеера

struct PlayerControlsView: View {
    @ObservedObject var vm: PlayerViewModel
    let onDismiss: () -> Void
    var onMinimize: (() -> Void)? = nil
    var onBackgroundTap: (() -> Void)? = nil

    @Binding var isInteracting: Bool
    var showControls: Bool
    var isSeeking: Bool
    let onScrubBegan: () -> Void
    var onInteraction: (() -> Void)? = nil

    @ObservedObject private var subtitleSettings = SubtitleSettings.shared
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared
    @Namespace private var bottomGlassNS

    private let quickReactionEmojis = ["🔥", "😂", "😮", "❤️", "😭", "👏"]

    private var hudAnimation: Animation {
        showControls
            ? .spring(duration: 0.38, bounce: 0.08)
            : .easeOut(duration: 0.26)
    }

    var body: some View {
        ZStack {
            // Лёгкое затемнение фона, когда контролы видны (не перехватывает касания, чтобы жесты и дабл-тап работали поверх открытого UI)
            LinearGradient(
                colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.45)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .opacity(showControls && !isSeeking ? 1 : 0)
            .animation(hudAnimation, value: showControls)
            .animation(.easeInOut(duration: 0.22), value: isSeeking)
            .ignoresSafeArea()

            // ── Элементы управления с мягким нативным блюром и пространственной анимацией ──
            ZStack {
                // ── Верхний и нижний блоки ───────────────────────
                VStack {
                    TopBarView(
                        vm: vm,
                        onDismiss: onDismiss,
                        onMinimize: onMinimize,
                        isInteracting: $isInteracting,
                        onInteraction: onInteraction
                    )
                        .padding(.top, 24) // Увеличенный отступ
                        .offset(y: showControls ? 0 : -16)
                        .scaleEffect(showControls ? 1.0 : 0.96, anchor: .top)
                        .opacity(isSeeking ? 0 : 1)
                        .blur(radius: isSeeking ? 8 : 0)
                        .animation(.easeInOut(duration: 0.22), value: isSeeking)

                    Spacer()

                    // ── Нижний блок в едином GlassEffectContainer для нативного Liquid Glass слипания ───────
                    GlassEffectContainer(spacing: 8) {
                        VStack(alignment: .trailing, spacing: 8) {
                            HStack(alignment: .bottom) {
                                PlayerTitleInfoView(
                                    vm: vm,
                                    currentTranslationName: vm.currentTranslationName,
                                    availableVoiceovers: vm.availableVoiceovers,
                                    onInteraction: onInteraction
                                )
                                .equatable()
                                .glassEffectID("voiceover", in: bottomGlassNS)
                                .layoutPriority(1)
                                .padding(.leading, 8)
                                
                                Spacer(minLength: 10)
                                
                                VStack(alignment: .trailing, spacing: 8) {
                                    if watchPartyRepo.isConnected {
                                        watchPartyReactionsBar
                                            .glassEffectID("wpReactions", in: bottomGlassNS)
                                            .transition(.move(edge: .trailing).combined(with: .opacity).combined(with: .scale(scale: 0.92)))
                                    }

                                    if vm.showSkipIntro {
                                        skipIntroButton
                                            .glassEffectID("skipIntro", in: bottomGlassNS)
                                            .transition(.move(edge: .trailing).combined(with: .opacity).combined(with: .scale(scale: 0.92)))
                                    }
                                    
                                    if vm.showSkipOutro {
                                        skipOutroButton
                                            .glassEffectID("skipOutro", in: bottomGlassNS)
                                            .transition(.move(edge: .trailing).combined(with: .opacity).combined(with: .scale(scale: 0.92)))
                                    }
                                    
                                    rightMenus(measurementOnly: true)
                                        .equatable()
                                        .anchorPreference(key: RightMenusBounds.self, value: .bounds) { $0 }
                                }
                                .padding(.trailing, 8)
                            }
                            .opacity(isSeeking ? 0 : 1)
                            .blur(radius: isSeeking ? 8 : 0)
                            .animation(.easeInOut(duration: 0.22), value: isSeeking)

                            SeekBarView(
                                vm: vm, timeTracker: vm.timeTracker, isInteracting: $isInteracting,
                                onInteraction: onInteraction, onScrubBegan: onScrubBegan
                            )
                                .glassEffectID("seekBar", in: bottomGlassNS)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 24) // Увеличенный отступ
                        }
                    }
                    .offset(y: showControls ? 0 : 18)
                    .scaleEffect(showControls ? 1.0 : 0.97, anchor: .bottom)
                }
                .ignoresSafeArea(edges: .vertical) // Игнорируем safe area для идеальной симметрии

            }
            .opacity(showControls ? 1 : 0)
            .blur(radius: showControls ? 0 : 14)
            .animation(hudAnimation, value: showControls)
            .allowsHitTesting(showControls)
            .tint(.white)

            // ── Плавающая кнопка «Пропустить заставку / титры» при скрытом интерфейсе ──
            if !showControls && !isSeeking && (vm.showSkipIntro || vm.showSkipOutro) {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(alignment: .trailing, spacing: 8) {
                            if vm.showSkipIntro {
                                skipIntroButton
                            }
                            if vm.showSkipOutro {
                                skipOutroButton
                            }
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 28)
                    }
                }
                .ignoresSafeArea(edges: .vertical)
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity).combined(with: .scale(scale: 0.92)),
                    removal: .opacity.combined(with: .scale(scale: 0.94))
                ))
            }
        }
        .animation(.spring(duration: 0.36, bounce: 0.14), value: vm.showSkipIntro)
        .animation(.spring(duration: 0.36, bounce: 0.14), value: vm.showSkipOutro)
        .animation(.spring(duration: 0.32, bounce: 0.12), value: showControls)
        // Measure the slot inside the HUD, render the actual native glass outside
        // its compound glass container, blur and scale compositing passes.
        .overlayPreferenceValue(RightMenusBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let rect = proxy[anchor]
                    rightMenus()
                        .equatable()
                        .frame(width: rect.width, height: 44)
                        .position(x: rect.midX, y: rect.midY)
                        .opacity(showControls && !isSeeking ? 1 : 0)
                        .animation(hudAnimation, value: showControls)
                        .animation(.easeInOut(duration: 0.22), value: isSeeking)
                        .allowsHitTesting(showControls && !isSeeking)
                        .accessibilityHidden(!showControls || isSeeking)
                }
            }
        }
    }

    private struct RightMenusBounds: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            if let next = nextValue() { value = next }
        }
    }

    private func rightMenus(measurementOnly: Bool = false) -> BottomRowView {
        BottomRowView(
            vm: vm,
            playbackRate: vm.playbackRate,
            availableQualities: vm.availableQualities,
            currentQualityKey: vm.currentQualityKey,
            availableSubtitles: vm.availableSubtitles,
            currentSubtitleUrl: vm.currentSubtitle?.url,
            subtitleFontSize: subtitleSettings.fontSize,
            streamSource: vm.streamSource,
            canSwitchSource: vm.canSwitchStreamSource,
            isSwitchingSource: vm.isSwitchingSource,
            onInteraction: onInteraction,
            measurementOnly: measurementOnly
        )
    }

    private var skipIntroButton: some View {
        Button {
            SlooshHaptics.selection()
            if let range = vm.introRange {
                vm.seek(to: range.upperBound + 0.5)
                vm.showSkipIntro = false
                vm.introRange = nil
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text("Пропустить заставку")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.white)
            .glassForeground()
            .padding(.horizontal, 18)
            .frame(height: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var skipOutroButton: some View {
        Button {
            SlooshHaptics.selection()
            if let range = vm.outroRange {
                vm.seek(to: range.upperBound + 0.5)
                vm.showSkipOutro = false
                vm.outroRange = nil
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text("Пропустить титры")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.white)
            .glassForeground()
            .padding(.horizontal, 18)
            .frame(height: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var watchPartyReactionsBar: some View {
        HStack(spacing: 2) {
            ForEach(quickReactionEmojis, id: \.self) { emoji in
                Button {
                    SlooshHaptics.like()
                    watchPartyRepo.sendReaction(emoji)
                    onInteraction?()
                } label: {
                    Text(emoji)
                        .font(.system(size: 16))
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.glassPress)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 38)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Реакции совместного просмотра")
    }
}

// MARK: - Инфо о текущем видео снизу слева (Капсула озвучки с логотипом студии/флагом)
// Оптимизировано: изолировано через Equatable от ежесекундного тика времени воспроизведения

struct PlayerTitleInfoView: View, Equatable {
    let vm: PlayerViewModel
    let currentTranslationName: String?
    let availableVoiceovers: [String]
    var onInteraction: (() -> Void)? = nil

    static func == (lhs: PlayerTitleInfoView, rhs: PlayerTitleInfoView) -> Bool {
        lhs.currentTranslationName == rhs.currentTranslationName &&
        lhs.availableVoiceovers == rhs.availableVoiceovers
    }

    var body: some View {
        let displayTitles = displayTranslationNames(for: availableVoiceovers)
        let activeIdx = resolveActiveVoiceoverIndex()
        if let info = buildActiveVoiceoverInfo(displayTitles: displayTitles, activeIndex: activeIdx) {
            voiceoverCapsule(info: info, displayTitles: displayTitles, activeIndex: activeIdx)
        }
    }

    // MARK: - Капсула озвучки

    @ViewBuilder
    private func voiceoverCapsule(info: VoiceoverDisplayInfo, displayTitles: [String], activeIndex: Int?) -> some View {
        if availableVoiceovers.count > 1 {
            Menu {
                Picker("Озвучка", selection: Binding(
                    get: { activeIndex ?? -1 },
                    set: { idx in
                        if idx >= 0 && idx < availableVoiceovers.count {
                            vm.switchVoiceover(to: availableVoiceovers[idx], at: idx)
                        }
                        onInteraction?()
                    }
                )) {
                    ForEach(Array(availableVoiceovers.enumerated()), id: \.offset) { idx, name in
                        let itemStudio = DubbingStudio.detect(from: name)
                        let itemTitle = idx < displayTitles.count ? displayTitles[idx] : name
                        let itemFlag = LanguageFlag.detect(from: name + " " + itemTitle)
                        if let itemStudio, itemStudio.hasAsset {
                            Label(LanguageFlag.stripLeadingEmoji(from: itemTitle), image: itemStudio.assetName).tag(idx)
                        } else if itemFlag.hasAsset {
                            Label(LanguageFlag.stripLeadingEmoji(from: itemTitle), image: itemFlag.assetName).tag(idx)
                        } else {
                            Text(itemTitle).tag(idx)
                        }
                    }
                }
            } label: {
                voiceoverCapsuleContent(info: info, isInteractive: true)
            }
            .buttonStyle(.glassPress)
            .menuOrder(.priority)
            .accessibilityLabel("Выбор озвучки: \(info.title)")
        } else {
            voiceoverCapsuleContent(info: info, isInteractive: false)
                .accessibilityLabel("Озвучка: \(info.title)")
        }
    }

    private func voiceoverCapsuleContent(info: VoiceoverDisplayInfo, isInteractive: Bool) -> some View {
        HStack(spacing: 7) {
            // Иконка: логотип студии или круглый флаг
            if let studio = info.studio, studio.hasAsset {
                Image(studio.assetName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else if info.flag.hasAsset {
                Image(info.flag.assetName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .glassForeground()
                    .frame(width: 22, height: 22)
            }

            // Название озвучки
            Text(info.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .glassForeground()
                .lineLimit(1)

            // Индикатор возможности выбора
            if isInteractive {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                    .glassForeground()
            }
        }
        .padding(.leading, (info.studio?.hasAsset == true || info.flag.hasAsset) ? 10 : 13)
        .padding(.trailing, isInteractive ? 11 : 13)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    // MARK: - Хелперы и Модели

    private struct VoiceoverDisplayInfo {
        let title: String
        let studio: DubbingStudio?
        let flag: LanguageFlag
    }

    private func buildActiveVoiceoverInfo(displayTitles: [String], activeIndex: Int?) -> VoiceoverDisplayInfo? {
        guard let raw = currentTranslationName ?? availableVoiceovers.first, !raw.isEmpty else {
            return nil
        }
        let idx = activeIndex ?? 0
        let formatted = idx < displayTitles.count ? displayTitles[idx] : cleanTranslationName(raw)
        let studio = DubbingStudio.detect(from: raw)
        let flag = LanguageFlag.detect(from: raw + " " + formatted)
        let title = LanguageFlag.stripLeadingEmoji(from: formatted)
        return VoiceoverDisplayInfo(title: title, studio: studio, flag: flag)
    }

    private func resolveActiveVoiceoverIndex() -> Int? {
        if let current = currentTranslationName {
            if let directIdx = availableVoiceovers.firstIndex(of: current) {
                return directIdx
            }
            if let matchIdx = availableVoiceovers.firstIndex(where: { allohaTranslationNamesMatch($0, current, exactOnly: true) }) {
                return matchIdx
            }
            if let matchIdx = availableVoiceovers.firstIndex(where: { allohaTranslationNamesMatch($0, current, exactOnly: false) }) {
                return matchIdx
            }
        }
        return availableVoiceovers.isEmpty ? nil : 0
    }
}
