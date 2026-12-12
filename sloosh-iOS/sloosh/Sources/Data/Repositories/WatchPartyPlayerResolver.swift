import Foundation
import SwiftUI
import AVFoundation

@MainActor
enum WatchPartyPlayerResolver {
    /// Resolves exact PlayerConfig matching the host's selected voiceover, season, episode, and stream source.
    /// Operates completely in the background without displaying SourceSelectionView or prompting the guest.
    static func resolveConfig(for session: WatchPartySession) async -> PlayerConfig? {
        let vm = DetailsViewModel()
        let movieId = session.mediaId
        let mediaType = session.mediaType
        let fallbackTitle = session.title

        await vm.loadDetails(id: movieId, type: mediaType)
        let resolvedKpId = vm.details?.ids?.kp ?? vm.details?.externalIds?.kp ?? (movieId.hasPrefix("kp_") ? Int(movieId.replacingOccurrences(of: "kp_", with: "")) : nil) ?? 0
        let resolvedTmdbId = vm.details?.externalIds?.tmdb ?? vm.details?.ids?.tmdb ?? (movieId.hasPrefix("tmdb_") ? Int(movieId.replacingOccurrences(of: "tmdb_", with: "")) : Int(movieId))
        let resolvedTitle = vm.details?.title ?? fallbackTitle
        let isTv: Bool? = {
            let lower = mediaType.lowercased()
            if lower == "tv" || lower == "serial" || lower == "series" { return true }
            if lower == "movie" { return false }
            if let seasons = vm.details?.seasons, !seasons.isEmpty { return true }
            return nil
        }()

        await vm.fetchSources(
            kpId: resolvedKpId,
            tmdbId: resolvedTmdbId,
            title: resolvedTitle,
            isTv: isTv
        )

        let statsKey = resolvedKpId > 0 ? "kp_\(resolvedKpId)" : (resolvedTmdbId.map { "tmdb_\($0)" } ?? "")
        if !statsKey.isEmpty {
            _ = await PlaybackAnalyticsService.shared.fetchMediaStats(mediaKey: statsKey)
        }
        let communityVoices = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: statsKey)

        guard let wrapper = vm.sourceResultWrapper else {
            ToastManager.shared.show(
                title: "Смотреть вместе",
                subtitle: "Источник видео пока недоступен",
                icon: "exclamationmark.circle",
                iconColor: .red
            )
            return nil
        }

        let isSource2 = (session.streamSource == "source2")
        let effectiveSource: MediaStreamSource
        let activeSeriesResult: AllohaApiResult?
        if isSource2 {
            if let col = wrapper.collapsResult {
                effectiveSource = .source2
                activeSeriesResult = col.apiResult
            } else {
                effectiveSource = .source1
                activeSeriesResult = wrapper.allohaResult
            }
        } else {
            if let alo = wrapper.allohaResult {
                effectiveSource = .source1
                activeSeriesResult = alo
            } else if let col = wrapper.collapsResult {
                effectiveSource = .source2
                activeSeriesResult = col.apiResult
            } else {
                effectiveSource = .source1
                activeSeriesResult = nil
            }
        }

        guard let result = activeSeriesResult else {
            ToastManager.shared.show(
                title: "Смотреть вместе",
                subtitle: "Видео не найдено в источниках стриминга",
                icon: "exclamationmark.circle",
                iconColor: .red
            )
            return nil
        }

        let isSerial = (session.season != nil && session.episode != nil) || result.isSerial
        let targetVoice = session.translationName

        let chosenTranslation: AllohaTranslation?
        let targetSeason = session.season
        let targetEpisode = session.episode
        let matchedSeasonObj = isSerial ? (result.seasons.first(where: { $0.season == (targetSeason ?? 1) }) ?? result.seasons.first) : nil
        let matchedEpisodeObj = isSerial ? (matchedSeasonObj?.episodes.first(where: { $0.episode == (targetEpisode ?? 1) }) ?? matchedSeasonObj?.episodes.first) : nil
        let finalSeason = isSerial ? (matchedSeasonObj?.season ?? targetSeason) : nil
        let finalEpisode = isSerial ? (matchedEpisodeObj?.episode ?? targetEpisode) : nil

        if isSerial {
            let translations = matchedEpisodeObj?.translations ?? []
            chosenTranslation = translations.first(where: { t in
                if let tId = session.translationId, t.id == String(tId) { return true }
                guard let targetVoice else { return false }
                return allohaTranslationNamesMatch(t.name, targetVoice, exactOnly: true)
            }) ?? translations.first(where: { t in
                guard let targetVoice else { return false }
                return allohaTranslationNamesMatch(t.name, targetVoice, exactOnly: false)
            }) ?? bestTranslation(in: translations, preferredName: targetVoice, communityPopularVoices: communityVoices) ?? translations.first
        } else {
            let translations = result.movie?.translations ?? result.seasons.first?.episodes.first?.translations ?? []
            chosenTranslation = translations.first(where: { t in
                if let tId = session.translationId, t.id == String(tId) { return true }
                guard let targetVoice else { return false }
                return allohaTranslationNamesMatch(t.name, targetVoice, exactOnly: true)
            }) ?? translations.first(where: { t in
                guard let targetVoice else { return false }
                return allohaTranslationNamesMatch(t.name, targetVoice, exactOnly: false)
            }) ?? bestTranslation(in: translations, preferredName: targetVoice, communityPopularVoices: communityVoices) ?? translations.first
        }

        guard let translation = chosenTranslation else {
            ToastManager.shared.show(
                title: "Смотреть вместе",
                subtitle: "Не удалось загрузить выбранную озвучку",
                icon: "exclamationmark.circle",
                iconColor: .red
            )
            return nil
        }

        let tmdb = vm.details?.externalIds?.tmdb ?? vm.details?.ids?.tmdb ?? Int(vm.details?.id ?? "")
        let kp = (wrapper.kpId ?? 0) > 0 ? wrapper.kpId! : (vm.details?.ids?.kp ?? 0)
        let resolvedKey = PreparedSourceCatalog.resolveMediaKey(kpId: kp, details: vm.details)
        let voices = result.allTranslationNames
        let customHeaders = effectiveSource == .source2 ? CollapsRepository.streamHeaders : nil
        let subs: [PlaybackSubtitle] = effectiveSource == .source2
            ? (finalSeason != nil && finalEpisode != nil ? (wrapper.collapsResult?.episodeSubtitles[EpisodeKey(season: finalSeason!, episode: finalEpisode!)] ?? []) : (wrapper.collapsResult?.movieSubtitles ?? []))
            : []

        let nowMs = WatchPartyRepository.shared.calibratedNowMs
        let syncTime = session.playback.targetPosition(at: nowMs)

        return PlayerConfig(
            iframeUrl: translation.iframeUrl.isEmpty ? nil : translation.iframeUrl,
            title: vm.details?.title ?? fallbackTitle,
            kpId: wrapper.kpId,
            season: finalSeason,
            episode: finalEpisode,
            voiceover: translation.name,
            streamUrl: (effectiveSource == .source2 && translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil,
            voices: voices,
            subtitles: subs,
            quality: nil,
            seriesResult: activeSeriesResult,
            customHeaders: customHeaders,
            mediaKey: resolvedKey,
            tmdbId: tmdb,
            posterUrl: vm.details?.displayPosterUrl ?? session.posterUrl,
            backdropUrl: vm.details?.displayBackdropUrl ?? vm.details?.displayPosterUrl ?? session.posterUrl,
            logoUrl: vm.details?.displayLogoUrl,
            source: effectiveSource,
            episodeSubtitles: effectiveSource == .source2 ? (wrapper.collapsResult?.episodeSubtitles ?? [:]) : [:],
            initialPlaybackTime: syncTime,
            isInitiallyPaused: !session.playback.isPlaying
        )
    }

    static func applyingPlayback(from session: WatchPartySession, to config: PlayerConfig) -> PlayerConfig {
        let nowMs = WatchPartyRepository.shared.calibratedNowMs
        return PlayerConfig(
            iframeUrl: config.iframeUrl,
            title: config.title,
            kpId: config.kpId,
            season: config.season,
            episode: config.episode,
            voiceover: config.voiceover,
            streamUrl: config.streamUrl,
            voices: config.voices,
            subtitles: config.subtitles,
            quality: config.quality,
            seriesResult: config.seriesResult,
            customHeaders: config.customHeaders,
            mediaKey: config.mediaKey,
            tmdbId: config.tmdbId,
            posterUrl: config.posterUrl,
            backdropUrl: config.backdropUrl,
            logoUrl: config.logoUrl,
            source: config.source,
            episodeSubtitles: config.episodeSubtitles,
            initialPlaybackTime: session.playback.targetPosition(at: nowMs),
            isInitiallyPaused: !session.playback.isPlaying,
            backupAllohaResult: config.backupAllohaResult,
            backupCollapsResult: config.backupCollapsResult
        )
    }
}
