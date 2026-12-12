import SwiftUI

struct PlayerConfig: Identifiable {
    let id = UUID()
    let iframeUrl: String?
    let title: String
    let kpId: Int?
    let season: Int?
    let episode: Int?
    let voiceover: String?
    let streamUrl: String?
    let voices: [String]
    let subtitles: [PlaybackSubtitle]
    let quality: VideoQualityPreference?
    let seriesResult: AllohaApiResult?
    let customHeaders: [String: String]?
    let mediaKey: String?
    let tmdbId: Int?
    let posterUrl: String?
    let backdropUrl: String?
    let logoUrl: String?
    let source: MediaStreamSource
    let episodeSubtitles: [EpisodeKey: [PlaybackSubtitle]]
    let initialPlaybackTime: Double?
    let isInitiallyPaused: Bool
    let backupAllohaResult: AllohaApiResult?
    let backupCollapsResult: CollapsParser.ParseResult?

    init(
        iframeUrl: String?,
        title: String,
        kpId: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        voiceover: String? = nil,
        streamUrl: String? = nil,
        voices: [String] = [],
        subtitles: [PlaybackSubtitle] = [],
        quality: VideoQualityPreference? = nil,
        seriesResult: AllohaApiResult? = nil,
        customHeaders: [String: String]? = nil,
        mediaKey: String? = nil,
        tmdbId: Int? = nil,
        posterUrl: String? = nil,
        backdropUrl: String? = nil,
        logoUrl: String? = nil,
        source: MediaStreamSource = .source1,
        episodeSubtitles: [EpisodeKey: [PlaybackSubtitle]] = [:],
        initialPlaybackTime: Double? = nil,
        isInitiallyPaused: Bool = false,
        backupAllohaResult: AllohaApiResult? = nil,
        backupCollapsResult: CollapsParser.ParseResult? = nil
    ) {
        self.iframeUrl = iframeUrl
        self.title = title
        self.kpId = kpId
        self.season = season
        self.episode = episode
        self.voiceover = voiceover
        self.streamUrl = streamUrl
        self.voices = voices
        self.subtitles = subtitles
        self.quality = quality
        self.seriesResult = seriesResult
        self.customHeaders = customHeaders
        self.mediaKey = mediaKey
        self.tmdbId = tmdbId
        self.posterUrl = posterUrl
        self.backdropUrl = backdropUrl
        self.logoUrl = logoUrl
        self.source = source
        self.episodeSubtitles = episodeSubtitles
        self.initialPlaybackTime = initialPlaybackTime
        self.isInitiallyPaused = isInitiallyPaused
        self.backupAllohaResult = backupAllohaResult
        self.backupCollapsResult = backupCollapsResult
    }
}

struct HomeDirectPlayWrapper: View {
    let movieId: String
    var mediaType: String? = nil
    let fallbackTitle: String
    var initialKpId: Int? = nil
    let onPlay: (PlayerConfig) -> Void
    
    @StateObject private var viewModel = DetailsViewModel()
    @State private var fetchAttempted = false
    
    var body: some View {
        SourceSelectionView(
            mode: .play,
            isLoading: (!fetchAttempted && !viewModel.hasFinishedSourceFetch) || viewModel.isFetchingSources || viewModel.isLoading,
            source1Result: viewModel.sourceResultWrapper?.allohaResult,
            source2Result: viewModel.sourceResultWrapper?.collapsResult,
            kpId: viewModel.sourceResultWrapper?.kpId,
            details: viewModel.details,
            fallbackTitle: fallbackTitle
        ) { translation, season, episode, quality, source, subs, headers in
            let wrapper = viewModel.sourceResultWrapper
            let tmdb = viewModel.details?.externalIds?.tmdb ?? viewModel.details?.ids?.tmdb ?? Int(viewModel.details?.id ?? "")
            let kp = (wrapper?.kpId ?? 0) > 0 ? wrapper!.kpId! : (viewModel.details?.ids?.kp ?? 0)
            let resolvedKey = PreparedSourceCatalog.resolveMediaKey(kpId: kp, details: viewModel.details)
            
            let activeSeriesResult = source == .source2 ? wrapper?.collapsResult?.apiResult : wrapper?.allohaResult
            let voices = activeSeriesResult?.allTranslationNames ?? []
            let config = PlayerConfig(
                iframeUrl: translation.iframeUrl.isEmpty ? nil : translation.iframeUrl,
                title: viewModel.details?.title ?? fallbackTitle,
                kpId: wrapper?.kpId,
                season: season,
                episode: episode,
                voiceover: translation.name,
                streamUrl: (source == .source2 && translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil,
                voices: voices,
                subtitles: subs,
                quality: quality,
                seriesResult: activeSeriesResult,
                customHeaders: source == .source2 ? headers : nil,
                mediaKey: resolvedKey,
                tmdbId: tmdb,
                posterUrl: viewModel.details?.displayPosterUrl,
                backdropUrl: viewModel.details?.displayBackdropUrl ?? viewModel.details?.displayPosterUrl,
                logoUrl: viewModel.details?.displayLogoUrl,
                source: source,
                episodeSubtitles: source == .source2 ? (wrapper?.collapsResult?.episodeSubtitles ?? [:]) : [:],
                backupAllohaResult: source == .source2 ? wrapper?.allohaResult : nil,
                backupCollapsResult: source == .source1 ? wrapper?.collapsResult : nil
            )
            onPlay(config)
        }
        .presentationDetents([.fraction(0.62)])
        .presentationDragIndicator(.visible)
        .task {
            let initialIsTv: Bool? = {
                if let mediaType {
                    let lower = mediaType.lowercased()
                    if lower == "tv" || lower == "serial" || lower == "series" { return true }
                    if lower == "movie" { return false }
                }
                return nil
            }()

            if let initialKpId = initialKpId, initialKpId > 0 {
                await viewModel.fetchSources(kpId: initialKpId, title: fallbackTitle, isTv: initialIsTv)
            } else {
                await viewModel.loadDetails(id: movieId, type: mediaType)
                let resolvedKpId = viewModel.details?.ids?.kp ?? viewModel.details?.externalIds?.kp ?? (movieId.hasPrefix("kp_") ? Int(movieId.replacingOccurrences(of: "kp_", with: "")) : nil) ?? 0
                let resolvedTmdbId = viewModel.details?.externalIds?.tmdb ?? viewModel.details?.ids?.tmdb ?? (movieId.hasPrefix("tmdb_") ? Int(movieId.replacingOccurrences(of: "tmdb_", with: "")) : Int(movieId))
                let resolvedTitle = viewModel.details?.title ?? fallbackTitle
                let isTv: Bool? = {
                    if let initialIsTv { return initialIsTv }
                    if let type = viewModel.details?.type?.lowercased() {
                        if type == "tv" || type == "serial" || type == "series" { return true }
                        if type == "movie" { return false }
                    }
                    if let seasons = viewModel.details?.seasons, !seasons.isEmpty { return true }
                    return nil
                }()
                await viewModel.fetchSources(
                    kpId: resolvedKpId,
                    tmdbId: resolvedTmdbId,
                    title: resolvedTitle,
                    isTv: isTv
                )
            }
            fetchAttempted = true
        }
    }
}
