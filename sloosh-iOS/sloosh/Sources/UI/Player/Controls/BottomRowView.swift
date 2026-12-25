import SwiftUI

// MARK: - Нижняя правая панель: источник | скорость | качество | субтитры
// Нативные Liquid Glass меню iOS с едиными компактными бейджами и адаптивной плотностью
// Оптимизировано: View изолировано через Equatable от ежесекундного тика currentTime в PlayerViewModel

struct BottomRowView: View, Equatable {
    let vm: PlayerViewModel
    let playbackRate: Float
    let availableQualities: [PlayerViewModel.PlaybackQualityOption]
    let currentQualityKey: String?
    let availableSubtitles: [PlaybackSubtitle]
    let currentSubtitleUrl: String?
    let subtitleFontSize: SubtitleFontSize
    let streamSource: MediaStreamSource
    let canSwitchSource: Bool
    let isSwitchingSource: Bool
    var onInteraction: (() -> Void)? = nil

    private let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    static func == (lhs: BottomRowView, rhs: BottomRowView) -> Bool {
        lhs.playbackRate == rhs.playbackRate &&
        lhs.currentQualityKey == rhs.currentQualityKey &&
        lhs.currentSubtitleUrl == rhs.currentSubtitleUrl &&
        lhs.subtitleFontSize == rhs.subtitleFontSize &&
        lhs.streamSource == rhs.streamSource &&
        lhs.canSwitchSource == rhs.canSwitchSource &&
        lhs.isSwitchingSource == rhs.isSwitchingSource &&
        lhs.availableQualities == rhs.availableQualities &&
        lhs.availableSubtitles == rhs.availableSubtitles
    }

    var body: some View {
        // Only one Menu per available action. Density changes inside its label,
        // never the native presenter or the shared interactive glass.
        BottomMenuDensityLayout {
            if canSwitchSource {
                sourceMenu()
            }
            speedMenu()
            if availableQualities.count > 1 {
                qualityMenu()
            }
            if !availableSubtitles.isEmpty {
                subtitlesMenu()
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
        .tint(.white)
    }

    // MARK: - Единый шаблон кнопки

    @ViewBuilder
    private func capsuleControlLabel(
        icon: String,
        badge: String?,
        isActive: Bool = true,
        isLoading: Bool = false,
        horizontalPadding: CGFloat
    ) -> some View {
        HStack(spacing: 4) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 15, alignment: .center)
            }

            if let badge, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .foregroundStyle(.white.opacity(isLoading ? 0.55 : (isActive ? 0.92 : 0.62)))
        .glassForeground(isEnabled: !isLoading)
        .padding(.horizontal, badge == nil ? max(horizontalPadding, 9) : horizontalPadding)
        .frame(minWidth: badge == nil ? 38 : nil, minHeight: 44, maxHeight: 44)
        .contentShape(Rectangle())
    }

    private func adaptiveControlLabel(
        icon: String,
        badges: BottomMenuBadges,
        isActive: Bool = true,
        isLoading: Bool = false
    ) -> some View {
        // ViewThatFits only owns labels, never a Menu. The layout proposes
        // the intrinsic width of the same density to every visible control.
        func label(_ density: BottomMenuDensity) -> some View {
            capsuleControlLabel(
                icon: icon,
                badge: badges[density],
                isActive: isActive,
                isLoading: isLoading,
                horizontalPadding: density.horizontalPadding
            )
            .fixedSize(horizontal: true, vertical: false)
        }

        return ViewThatFits(in: .horizontal) {
            label(.full)
            label(.compact)
            label(.minimal)
        }
    }

    // MARK: - Источник (Основной / Резервный)

    private func sourceMenu() -> some View {
        let badges = BottomMenuBadges(
            full: streamSource.shortTitle,
            compact: (streamSource == .source2 || isSwitchingSource) ? streamSource.shortTitle : nil,
            minimal: nil
        )

        return Menu {
            Section("Источник") {
                ForEach(MediaStreamSource.allCases) { source in
                    Button {
                        if source != streamSource {
                            vm.switchStreamSource(to: source, automatic: false)
                        }
                        onInteraction?()
                    } label: {
                        if source == streamSource {
                            Label(source.title, systemImage: "checkmark")
                        } else {
                            Text(source.title)
                        }
                    }
                }
            }
        } label: {
            adaptiveControlLabel(
                icon: "server.rack",
                badges: badges,
                isActive: true,
                isLoading: isSwitchingSource
            )
        }
        .disabled(isSwitchingSource)
        .buttonStyle(.glassPress)
        .menuOrder(.priority)
        .accessibilityLabel("Источник: \(streamSource.title)")
        .layoutValue(key: BottomMenuBadgesKey.self, value: badges)
    }

    // MARK: - Скорость (спидометр + 1.0x)

    private func speedMenu() -> some View {
        let isCustomSpeed = abs(playbackRate - 1.0) > 0.01
        let badges = BottomMenuBadges(
            full: speedLabel,
            compact: isCustomSpeed ? speedLabel : nil,
            minimal: isCustomSpeed ? speedLabel : nil
        )

        return Menu {
            ForEach(speeds, id: \.self) { rate in
                Button {
                    vm.setPlaybackRate(rate)
                    onInteraction?()
                } label: {
                    HStack {
                        Text(rateLabel(rate))
                        if abs(playbackRate - rate) < 0.01 {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            adaptiveControlLabel(
                icon: "gauge.with.needle",
                badges: badges
            )
        }
        .buttonStyle(.glassPress)
        .menuOrder(.priority)
        .accessibilityLabel("Скорость воспроизведения: \(speedLabel)")
        .layoutValue(key: BottomMenuBadgesKey.self, value: badges)
    }

    // MARK: - Качество (шестеренка + 1080p, 720p, Авто)

    private func qualityMenu() -> some View {
        let badges = BottomMenuBadges(full: qualityLabel, compact: qualityLabel, minimal: qualityLabel)
        return Menu {
            Picker("Качество", selection: Binding(
                get: { currentQualityKey ?? "" },
                set: { qKey in
                    vm.changeQuality(to: qKey)
                    onInteraction?()
                }
            )) {
                ForEach(availableQualities, id: \.key) { q in
                    Text(q.key).tag(q.key)
                }
            }
        } label: {
            adaptiveControlLabel(
                icon: "gearshape",
                badges: badges
            )
        }
        .buttonStyle(.glassPress)
        .menuOrder(.priority)
        .accessibilityLabel("Качество видео: \(qualityLabel)")
        .layoutValue(key: BottomMenuBadgesKey.self, value: badges)
    }

    // MARK: - Субтитры (RU / EN / Выкл)

    private func subtitlesMenu() -> some View {
        let isSubtitlesOn = currentSubtitleUrl != nil
        let activeSub = activeSubtitle
        let activeBadge = isSubtitlesOn ? (activeSub?.shortBadge ?? "Вкл") : nil
        let badges = BottomMenuBadges(
            full: activeBadge ?? "Выкл",
            compact: activeBadge,
            minimal: activeBadge
        )

        return Menu {
            Section {
                Picker("Субтитры", selection: Binding(
                    get: { currentSubtitleUrl ?? "none" },
                    set: { url in
                        if url == "none" {
                            vm.setSubtitle(nil)
                        } else if let sub = availableSubtitles.first(where: { $0.url == url }) {
                            vm.setSubtitle(sub)
                        }
                        onInteraction?()
                    }
                )) {
                    Text("Выключены").tag("none")
                    ForEach(availableSubtitles, id: \.url) { sub in
                        Text(sub.label).tag(sub.url)
                    }
                }
            }

            Section {
                Menu {
                    Picker("Размер", selection: Binding(
                        get: { subtitleFontSize },
                        set: { size in
                            withAnimation(.easeInOut(duration: 0.15)) {
                                SubtitleSettings.shared.fontSize = size
                            }
                            onInteraction?()
                        }
                    )) {
                        ForEach(SubtitleFontSize.allCases) { size in
                            Text(size.title).tag(size)
                        }
                    }
                } label: {
                    Label("Размер текста", systemImage: "textformat.size")
                }
            }
        } label: {
            adaptiveControlLabel(
                icon: isSubtitlesOn ? "captions.bubble.fill" : "captions.bubble",
                badges: badges,
                isActive: isSubtitlesOn
            )
        }
        .buttonStyle(.glassPress)
        .menuOrder(.priority)
        .accessibilityLabel(isSubtitlesOn ? "Субтитры: \(activeSub?.label ?? "включены")" : "Субтитры: выключены")
        .layoutValue(key: BottomMenuBadgesKey.self, value: badges)
    }

    private var activeSubtitle: PlaybackSubtitle? {
        guard let url = currentSubtitleUrl else { return nil }
        return availableSubtitles.first(where: { $0.url == url })
    }

    // MARK: - Хелперы

    private var speedLabel: String {
        switch playbackRate {
        case 1.0: return "1.0x"
        case 0.5: return "0.5x"
        case 0.75: return "0.75x"
        case 1.25: return "1.25x"
        case 1.5: return "1.5x"
        case 2.0: return "2.0x"
        default:
            if playbackRate == floor(playbackRate) {
                return String(format: "%.1fx", playbackRate)
            } else {
                return String(format: "%.2gx", playbackRate)
            }
        }
    }

    private func rateLabel(_ rate: Float) -> String {
        switch rate {
        case 1.0: return "Обычная (1.0x)"
        case 0.5: return "0.5x"
        case 0.75: return "0.75x"
        case 1.25: return "1.25x"
        case 1.5: return "1.5x"
        case 2.0: return "2.0x"
        default:  return String(format: "%.2gx", rate)
        }
    }

    private var qualityLabel: String {
        guard let key = currentQualityKey, !key.isEmpty else {
            return "Авто"
        }
        let lower = key.lowercased()
        if lower.contains("авто") || lower.contains("auto") {
            return "Авто"
        }
        if lower.contains("1080") {
            return "1080p"
        }
        if lower.contains("720") {
            return "720p"
        }
        if lower.contains("480") {
            return "480p"
        }
        if lower.contains("360") {
            return "360p"
        }
        if lower.contains("4k") || lower.contains("2160") {
            return "4K"
        }
        if key.hasSuffix("p") || key.hasSuffix("P") {
            return key
        }
        return "\(key)p"
    }
}
