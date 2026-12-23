import Foundation
#if canImport(Network)
import Network
#endif

@main
struct PlaybackVoiceoverAndAdTests {
    #if canImport(Network)
    // Keep both listeners open to verify real ephemeral binds on Apple hosts.
    private static func openLoopback() throws -> NWListener {
        let socket = try HlsListenerState.makeListener(port: .any)
        let ready = DispatchSemaphore(value: 0)
        socket.newConnectionHandler = { $0.cancel() }
        socket.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        socket.start(queue: DispatchQueue(label: "test.hls.loopback"))
        precondition(ready.wait(timeout: .now() + 5) == .success, "Loopback did not become ready")
        return socket
    }
    #endif

    static func main() {
        var count = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                fputs("FAIL: \(message)\n", stderr)
            }
            precondition(condition, message)
            count += 1
        }

        #if canImport(Network)
        do {
            let first = try openLoopback()
            defer { first.cancel() }
            let second = try openLoopback()
            defer { second.cancel() }
            check(first.port != nil && second.port != nil && first.port != second.port, "Concurrent listeners use distinct ports")
        } catch { fatalError("Loopback bind failed: \(error)") }
        #endif

        var binding = HlsListenerState()
        let oldRoute = URL(string: "http://127.0.0.1:8181/proxy/stream.m3u8?url=Zg&q=720p")!
        let localRoute = URL(string: "http://127.0.0.1:0/local/a%20b/local.m3u8")!
        let warm = binding.begin()!
        check(binding.begin() == nil && binding.port == 0, "Coalesce warmup and first play, let the OS choose the port")
        check(!binding.ready(warm, port: 0) && binding.playbackURL(oldRoute) == nil, "No asset before a real bind")
        check(binding.ready(warm, port: 51001) && binding.begin() == nil, "Reuse ready listener")
        check(binding.playbackURL(oldRoute)?.absoluteString == "http://127.0.0.1:51001/proxy/stream.m3u8?url=Zg&q=720p",
              "Rebind quality route without changing query")
        check(binding.playbackURL(localRoute)?.absoluteString == "http://127.0.0.1:51001/local/a%20b/local.m3u8",
              "Downloaded playlist retains escaped path")
        check(binding.playbackURL(URL(string: "https://example.com/movie.mp4")!) == nil, "Do not rewrite remote URLs")
        check(binding.failed(warm) != nil && binding.begin() == nil && binding.readyPort == nil, "One retry when foreground socket dies")
        let resume = binding.begin(retryOf: warm)!
        check(binding.port == 51001 && binding.failed(resume) != nil && binding.port == 0, "Busy previous port falls back to system allocation")
        let recovery = binding.begin(retryOf: resume)!
        check(binding.ready(recovery, port: 51002) && binding.failed(warm) == nil && binding.playbackURL(oldRoute)?.port == 51002,
              "Ignore stale failure after recovery")
        _ = binding.failed(recovery)
        binding.stop()
        check(binding.begin(retryOf: recovery) == nil && !binding.ready(recovery, port: 51002), "Stop invalidates stale retries and callbacks")
        var attempt = binding.begin()!
        for _ in 0..<3 {
            check(binding.failed(attempt) != nil && binding.failed(attempt) == nil, "One retry per failure")
            attempt = binding.begin(retryOf: attempt)!
        }
        check(binding.failed(attempt) == nil && binding.begin(retryOf: attempt) == nil && binding.begin() != nil,
              "Exhaustion stops automatic restarts but allows an explicit retry")

        let movie = NSObject()
        let replacement = NSObject()
        func startScrub() -> PlayerScrubSession {
            PlayerScrubSession(item: movie, duration: 7200, initialFraction: 0.25, touchX: 120)!
        }
        var tap = startScrub()
        check(tap.preview(fraction: 0.9, touchX: 121) == nil &&
              tap.finish(fraction: 0.9, touchX: 121, item: movie, duration: 7200) == nil,
              "Ignore a tap even if the native control changes value under the finger")
        var drag = startScrub()
        check(drag.preview(fraction: 0.75, touchX: 140) == 5400, "Trust native value, not distance")
        check(drag.preview(fraction: 0.5, touchX: 120) == 3600, "Reversal still previews native value")
        check(drag.finish(fraction: 0.5, touchX: nil, item: movie, duration: 7210) == 3600,
              "Release without touch metadata uses original duration after drag")
        check(drag.finish(fraction: 0.5, touchX: 155, item: movie, duration: 7210) == nil,
              "Value change and touch up commit once")
        var quick = startScrub()
        check(quick.finish(fraction: 0.125, touchX: 100, item: movie, duration: 7200) == 900,
              "Quick swipe without intermediate updates")
        var lastSample = startScrub()
        check(lastSample.preview(fraction: -0.1, touchX: 70) == 0, "Clamp at start")
        check(lastSample.finish(fraction: 0.375, touchX: 160, item: movie, duration: 7200) == 2700,
              "Final UIKit value wins over earlier preview")
        var unchanged = startScrub()
        _ = unchanged.preview(fraction: 0.5, touchX: 150)
        check(unchanged.finish(fraction: 0.25, touchX: 120, item: movie, duration: 7200) == nil,
              "Returning to the initial value does not restart playback")
        var cancelled = startScrub()
        _ = cancelled.preview(fraction: 0.8, touchX: 230)
        check(cancelled.finish(fraction: nil, touchX: nil, item: movie, duration: 7200) == nil,
              "Cancellation never commits a preview")
        check(cancelled.finish(fraction: 0.8, touchX: 230, item: movie, duration: 7200) == nil,
              "Delayed touch up after cancellation cannot seek")
        var systemChange = startScrub()
        check(systemChange.finish(fraction: 0.5, touchX: nil, item: movie, duration: 7200) == 3600,
              "UIKit value without a final UITouch still seeks")
        var switched = startScrub()
        check(switched.preview(fraction: 1.1, touchX: 400) == 7200 &&
              switched.finish(fraction: 1, touchX: 400, item: replacement, duration: 7200) == nil,
              "A source or episode switch invalidates an old drag")
        var shortened = startScrub()
        check(shortened.finish(fraction: 1, touchX: 420, item: movie, duration: 7100) == 7100, "Clamp to changed duration")
        check(PlayerScrubSession.time(fraction: .nan, duration: 7200) == nil, "Ignore nonfinite slider values")
        check(PlayerScrubSession.time(fraction: 0.5, duration: 7200) == 3600, "Non-touch adjustment")
        for invalid: Double in [.infinity, -.infinity, .nan, -1, .greatestFiniteMagnitude] {
            check(PlayerTimeSafety.wholeSeconds(invalid) == nil, "Invalid progress cannot trap")
        }
        check(PlayerTimeSafety.wholeSeconds(125.9) == 125, "Progress saves use whole seconds")
        check(PlayerScrubSession.fraction(time: .nan, duration: 7200) == 0 &&
              PlayerScrubSession.fraction(time: 7201, duration: 7200) == 1, "Safe display range")
        check(PlayerScrubSession(item: movie, duration: .infinity, initialFraction: 0, touchX: 0) == nil, "Live or unknown duration")
        for backup in [false, true] {
            let action = AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 5, secondsSinceLastProxyTransfer: .infinity, bufferGrew: false,
                isConnected: true, stage1Sent: false, stage2Sent: false, hasMirrorAvailable: false, isCollaps: backup)
            check(action == .nudgeEdgeAndPlay, "The first stalled transfer still triggers recovery")
        }
        check(AllohaPlaybackResiliencePolicy.stallTiming(elapsed: 5.2, proxyIdle: .infinity)
              == "elapsed=5s, proxyIdle=no-transfer", "Logging the first stall must not trap")
        check(AllohaPlaybackResiliencePolicy.stallTiming(elapsed: 12.9, proxyIdle: 10.1)
              == "elapsed=12s, proxyIdle=10s", "Preserve normal recovery timing")
        check(AllohaPlaybackResiliencePolicy.stallTiming(elapsed: .nan, proxyIdle: .greatestFiniteMagnitude)
              == "elapsed=unknown, proxyIdle=unknown", "Invalid timing must not trap")

        let window = 499.98..<509.98
        check(!HlsSegmentShield.coversAudio(window, video: 490..<500), "Previous video tail cannot authorize next audio")
        check(HlsSegmentShield.coversAudio(window, video: 500..<510), "Minor AAC boundary drift allowed")
        check(!HlsSegmentShield.coversAudio(window, video: 500..<505), "Partial video cannot authorize entire audio")
        check(!HlsSegmentShield.coversAudio(500..<500, video: 500..<510), "Reject empty interval")
        for mask in 0..<16 {
            let probe = HlsSegmentShield.needsClipAudioProbe(
                sameVerifiedEdge: mask & 1 != 0, hasBaseline: mask & 2 != 0,
                blackout: mask & 4 != 0, quarantined: mask & 8 != 0
            )
            check(probe == (mask != 3), "Only a matching clean edge and baseline may skip a probe")
        }

        // 1. Studio aliases and false-positive separation
        check(allohaTranslationNamesMatch("Red Head Sound", "RHS", exactOnly: false), "Studio aliases RHS and Red Head Sound must match")
        check(allohaTranslationNamesMatch("LostFilm", "Лостфильм", exactOnly: false), "LostFilm and Лостфильм must match")
        check(!allohaTranslationNamesMatch("Novamedia", "Amedia", exactOnly: false), "Novamedia must never match Amedia via substring")
        check(!allohaTranslationNamesMatch("UATeam", "НеЗупиняйПродакшн (укр)", exactOnly: true), "Exact match must distinguish two Ukrainian studios")
        check(!allohaTranslationNamesMatch("UATeam", "НеЗупиняйПродакшн (укр)", exactOnly: false), "Fuzzy match must distinguish two distinct Ukrainian studios")
        check(!allohaTranslationNamesMatch("Eng.Original", "Eng Commentary", exactOnly: true), "Exact match must distinguish distinct English tracks")

        // 2. Collaps sparse track suffix ("eng7" on 7-track manifest) + single DEFAULT=YES
        let collapsMaster = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="https://cdn.interkh.com/v/index-a1.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus1",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="ru",URI="https://cdn.interkh.com/v/index-a2.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="ukr2",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="uk",URI="https://cdn.interkh.com/v/index-a3.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="eng4",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="en",URI="https://cdn.interkh.com/v/index-a4.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,AUDIO="audio0"
        https://cdn.interkh.com/v/index-v1.m3u8
        """
        let collapsVoices = ["Кравец-Рекордз", "LostFilm", "UATeam", "Eng.Original"]
        let rewrittenCollaps = PlaybackHlsRewriter.rewrite(
            master: collapsMaster,
            voices: collapsVoices,
            mediaId: "kp_464963",
            preferredVoiceName: "Eng.Original",
            isCollaps: true
        )
        check(!rewrittenCollaps.contains("#EXT-X-START:TIME-OFFSET=4.0"), "Collaps master does not clip intro with hardcoded 4.0s offset")
        check(rewrittenCollaps.contains("NAME=\"Eng.Original\""), "Sparse suffix eng4 still maps cleanly to ordinal track Eng.Original")
        let defaultYesMatches = rewrittenCollaps.components(separatedBy: "DEFAULT=YES").count - 1
        check(defaultYesMatches == 1, "Only one track may be marked DEFAULT=YES")
        check(rewrittenCollaps.contains("NAME=\"Eng.Original\",DEFAULT=YES,AUTOSELECT=YES") || rewrittenCollaps.contains("NAME=\"Eng.Original\"") && rewrittenCollaps.components(separatedBy: "\n").first(where: { $0.contains("NAME=\"Eng.Original\"") })?.contains("DEFAULT=YES") == true, "Eng.Original must receive DEFAULT=YES")
        check(rewrittenCollaps.components(separatedBy: "\n").first(where: { $0.contains("NAME=\"Кравец-Рекордз\"") })?.contains("DEFAULT=NO") == true, "Original CDN default rus0 must be cleared to DEFAULT=NO")

        // 3. Non-generic CDN track names must still update DEFAULT/AUTOSELECT
        let namedMaster = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="English",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="en",URI="a0.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="Дубляж",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="ru",URI="a1.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="Дубляж (Пифагор)",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="ru",URI="a2.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,AUDIO="audio0"
        v1.m3u8
        """
        let rewrittenNamed = PlaybackHlsRewriter.rewrite(
            master: namedMaster,
            voices: [],
            mediaId: "kp_123",
            preferredVoiceName: "Дубляж"
        )
        let namedLines = rewrittenNamed.components(separatedBy: "\n")
        check(namedLines.filter { $0.contains("DEFAULT=YES") }.count == 1, "Exact preference picks only one DEFAULT=YES among Дубляж and Дубляж (Пифагор)")
        check(namedLines.first(where: { $0.contains("NAME=\"Дубляж\"") })?.contains("DEFAULT=YES") == true, "Exact track Дубляж becomes DEFAULT=YES")
        check(namedLines.first(where: { $0.contains("NAME=\"English\"") })?.contains("DEFAULT=NO") == true, "Previous default English becomes DEFAULT=NO")

        // 4. Dedicated single-track variant preserves selected preferredVoiceName
        let singleTrackMaster = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="a0.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,AUDIO="audio0"
        v1.m3u8
        """
        let singleRewritten = PlaybackHlsRewriter.rewrite(
            master: singleTrackMaster,
            voices: ["Original", "Дубляж", "Red Head Sound"],
            mediaId: "kp_99",
            preferredVoiceName: "Red Head Sound"
        )
        check(singleRewritten.contains("NAME=\"Red Head Sound\""), "Dedicated single-track stream adopts matched preferredVoiceName instead of voices[0]")

        // 5. Ad block stripping & Collaps media offset
        let mediaWithAds = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        seg-1-v1.ts
        #EXT-X-CUE-OUT:DURATION=15
        #EXTINF:15.0,
        https://ads.example.com/preroll.ts
        #EXT-X-CUE-IN
        #EXT-X-DISCONTINUITY
        #EXTINF:5.0,
        https://distribrey.com/ad/banner.ts
        #EXT-X-DISCONTINUITY
        #EXT-X-CUE-OUT:DURATION=5
        #EXTINF:5.0,
        https://liftapp.ink/promo.ts
        #EXT-X-CUE-IN
        #EXTINF:10.0,
        seg-2-v1.ts
        #EXT-X-ENDLIST
        """
        let filteredMedia = PlaybackHlsRewriter.rewriteMediaPlaylist(
            content: mediaWithAds,
            baseUrl: URL(string: "https://cdn.collaps-mirror.example/v/index-v1.m3u8")!,
            isCollaps: true
        ) { "proxy/\($0)" }
        check(!filteredMedia.contains("#EXT-X-START:TIME-OFFSET=4.0"), "Collaps media playlist does not emit hardcoded 4.0s offset")
        check(!filteredMedia.contains("preroll.ts") && !filteredMedia.contains("distribrey.com") && !filteredMedia.contains("liftapp.ink"), "Spliced SCTE35 and external ad discontinuity segments are stripped")
        check(filteredMedia.contains("proxy/seg-1-v1.ts") && filteredMedia.contains("proxy/seg-2-v1.ts"), "Genuine content segments are preserved and rewritten")

        let multiCdnMedia = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        https://cdn-edge-2.otherhost.example/movie/seg-1.ts
        #EXT-X-ENDLIST
        """
        let preservedMultiCdn = PlaybackHlsRewriter.rewriteMediaPlaylist(
            content: multiCdnMedia,
            baseUrl: URL(string: "https://cdn-edge-1.primaryhost.example/movie/index.m3u8")!,
            isCollaps: false
        ) { $0 }
        check(preservedMultiCdn.contains("https://cdn-edge-2.otherhost.example/movie/seg-1.ts"), "Regular cross-CDN segments outside discontinuity must not be stripped")

        // 6. CollapsParser preserves slot indices when audio.names contains empty strings
        let sparseHtml = """
        <html><script>
        makePlayer({hls: "https://cdn.example.com/master.m3u8", audio: {"names": ["", "LostFilm", "delete", "Eng.Original"]}});
        </script></html>
        """
        if let parsed = CollapsParser.parseCatalog(embedHtml: sparseHtml, defaultTitle: "Test") {
            let names = parsed.apiResult.movie?.translations.map(\.name) ?? []
            check(names == ["Дорожка 1", "LostFilm", "Дорожка 3", "Eng.Original"], "CollapsParser must keep 1:1 positional indices without dropping empty slots")
        } else {
            preconditionFailure("CollapsParser failed to parse valid sparse HTML")
        }

        // 7. findMatchingAudioVariant checks studio words before generic language tag fallback
        let variants: [[String: Any]] = [
            ["title": "Кравец (Русский)", "url": "https://cdn.test/kravec.m3u8"],
            ["title": "А. Гаврилов (Русский)", "url": "https://cdn.test/gavrilov.m3u8"]
        ]
        let matched = findMatchingAudioVariant(in: variants, for: "Гаврилов (Русский)")
        check((matched?["url"] as? String) == "https://cdn.test/gavrilov.m3u8", "Author token match wins over first generic Russian language tag")

        // 8. Large multi-season / multi-dub AllohaSourceAvailabilityIndex correctness & speed
        var seasonsFixture: [AllohaSeason] = []
        let baseDubs: [String] = [
            "Red Head Sound", "HDrezka Studio", "LostFilm", "Kubik v Kube (18+)",
            "TVShows", "NewStudio", "Jaskier", "AlexFilm", "RuDub", "ColdFilm",
            "LE-Production", "Dragon Money Studio", "Оригинал", "Український"
        ] + (1...26).map { "Озвучка Студия \($0) (Russian) AC3 5.1" }

        for s in 1...5 {
            var epsFixture: [AllohaEpisode] = []
            for e in 1...8 {
                var epTranslations: [AllohaTranslation] = baseDubs.enumerated().map { idx, name in
                    let effectiveName = (s == 5 && name == "Red Head Sound") ? "RHS" : name
                    return AllohaTranslation(
                        id: "\(s)_\(e)_\(idx)",
                        name: effectiveName,
                        iframeUrl: "https://example.test/e/\(s)/\(e)/\(idx)",
                        streamUrl: nil
                    )
                }
                if s <= 4 {
                    epTranslations.append(AllohaTranslation(
                        id: "\(s)_\(e)_exclusive",
                        name: "Пифагор Дубляж",
                        iframeUrl: "https://example.test/e/\(s)/\(e)/ex",
                        streamUrl: nil
                    ))
                }
                epTranslations.append(AllohaTranslation(
                    id: "\(s)_\(e)_sub",
                    name: "Русские субтитры",
                    iframeUrl: "https://example.test/e/\(s)/\(e)/sub",
                    streamUrl: nil
                ))
                epsFixture.append(AllohaEpisode(season: s, episode: e, translations: epTranslations))
            }
            seasonsFixture.append(AllohaSeason(season: s, episodes: epsFixture))
        }
        let heavySeries = AllohaApiResult(title: "The Boys Fixture", isSerial: true, movie: nil, seasons: seasonsFixture)
        let t0 = Date().timeIntervalSinceReferenceDate
        let index = AllohaSourceAvailabilityIndex(result: heavySeries, effectiveIsSerial: true)
        var availableChecks = 0
        for s in index.sortedSeasons {
            _ = index.seasonHasTranslation(season: s, name: "Пифагор Дубляж")
            _ = index.seasonHasTranslation(season: s, name: "Red Head Sound")
            for e in index.episodesBySeason[s] ?? [] {
                if index.episodeHasTranslation(season: s, episode: e, name: "LostFilm") {
                    availableChecks += 1
                }
            }
        }
        let elapsed = Date().timeIntervalSinceReferenceDate - t0
        check(index.sortedSeasons == [1, 2, 3, 4, 5], "Sorted seasons preserved")
        check(!index.sortedNames.contains("Русские субтитры"), "Subtitles must be excluded from voiceovers list")
        check(index.seasonHasTranslation(season: 1, name: "Пифагор Дубляж"), "Season 1 includes Пифагор Дубляж")
        check(!index.seasonHasTranslation(season: 5, name: "Пифагор Дубляж"), "Season 5 excludes missing Пифагор Дубляж")
        check(index.seasonHasTranslation(season: 5, name: "Red Head Sound"), "Season 5 fuzzy-matches RHS alias to Red Head Sound")
        check(index.episode(season: 3, episode: 5)?.episode == 5, "O(1) episode lookup returns matching episode")
        check(availableChecks == 40, "All 40 episodes report LostFilm available")
        check(elapsed < 1.0, "40-episode x 40-dub index build and queries must complete fast (took \(elapsed)s)")

        // 9. Collaps cinemascope 1272x530 maps to 720p and caps higher requested preference (1080p -> 720p) identically
        check(PlaybackHlsRewriter.normalizeResolutionLabel(width: 1272, height: 530) == "720p", "Cinemascope 1272x530 normalizes to 720p")
        let cinemascopeMaster = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="a0.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover-audio-0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="a0_fail.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1272x530,AUDIO="audio0"
        720.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,AUDIO="audio0"
        360.m3u8
        """
        let cappedFrom1080 = PlaybackHlsRewriter.rewrite(
            master: cinemascopeMaster,
            voices: ["Red Head Sound"],
            mediaId: "kp_460586",
            targetQuality: "1080p",
            isCollaps: true
        )
        let exact720 = PlaybackHlsRewriter.rewrite(
            master: cinemascopeMaster,
            voices: ["Red Head Sound"],
            mediaId: "kp_460586",
            targetQuality: "720p",
            isCollaps: true
        )
        check(cappedFrom1080 == exact720, "1080p target on 720p max Collaps stream produces identical rewritten playlist as 720p")
        check(cappedFrom1080.contains("720.m3u8") && !cappedFrom1080.contains("360.m3u8"), "Highest tier kept and lower tier filtered")
        check(!cappedFrom1080.contains("failover-audio-0"), "Failover duplicate audio group must be stripped")

        // 10. HlsSegmentShield catches real 60fps liftapp.ink banner SPS and preserves failover metadata
        let bannerSpsData = hexToData(HlsSegmentShield.knownBannerSpsHex)
        let parsedBannerSps = HlsSegmentShield.parseH264Sps(bannerSpsData)
        check(parsedBannerSps?.profileIdc == 100, "Known banner SPS parses as High profile (100)")
        check(parsedBannerSps?.levelIdc == 32, "Known banner SPS parses as Level 3.2 (32)")
        check(parsedBannerSps?.width == 1280 && parsedBannerSps?.height == 720, "Known banner SPS parses 1280x720 dimensions")
        check(parsedBannerSps?.fps == 60.0, "Known banner SPS parses 60.0 fps")

        let movie720Sps = makeSyntheticH264Sps(
            profileIdc: 77,
            levelIdc: 31,
            widthMbsMinus1: 79,
            heightMbsMinus1: 44,
            numUnits: 1001,
            timeScale: 48_000
        )
        let parsedMovie720Sps = HlsSegmentShield.parseH264Sps(movie720Sps)
        check(parsedMovie720Sps?.profileIdc == 77 && parsedMovie720Sps?.levelIdc == 31, "Synthetic movie SPS parses Main@L3.1")
        check(parsedMovie720Sps?.width == 1280 && parsedMovie720Sps?.height == 720, "Synthetic movie SPS parses 1280x720")
        check(abs((parsedMovie720Sps?.fps ?? 0) - 23.976) < 0.01, "Synthetic movie SPS parses ~23.976 fps")

        let movie720Ts = makeSyntheticTsPrefix(sps: movie720Sps)
        let bannerTs = makeSyntheticTsPrefix(sps: bannerSpsData)

        let v1SegmentUrl = URL(string: "https://fzgbzcajzbbb.interkh.com/hls/seg-59-v1.ts")!
        let v2SegmentUrl = URL(string: "https://fzgbzcajzbbb.interkh.com/hls/seg-59-v2.ts")!
        let audioSegmentUrl = URL(string: "https://fzgbzcajzbbb.interkh.com/hls/seg-59-a1.ts")!
        check(HlsSegmentShield.isInspectableVideoSegment(url: v1SegmentUrl, isCollaps: true, rangeHeader: nil), "Collaps video TS is inspectable")
        check(!HlsSegmentShield.isInspectableVideoSegment(url: audioSegmentUrl, isCollaps: true, rangeHeader: nil), "Audio TS chunk skips video shield")
        check(!HlsSegmentShield.isInspectableVideoSegment(url: v1SegmentUrl, isCollaps: true, rangeHeader: "bytes=1880-3760"), "Non-zero byte range skips SPS shield")
        check(HlsSegmentShield.tierKey(for: v1SegmentUrl) == "v1" && HlsSegmentShield.tierKey(for: v2SegmentUrl) == "v2", "Quality tiers get separate SPS baselines")

        let cleanMovieVerdict = HlsSegmentShield.evaluateSegment(
            prefixData: movie720Ts,
            isComplete: false,
            expectedContentLength: 1_450_000,
            eTag: "\"69f-162008\"",
            baselineSps: nil,
            declaredMaxFps: 24.0
        )
        check(cleanMovieVerdict == .clean(baselineSpsToRecord: movie720Sps), "Clean movie segment records baseline SPS")

        // Cold-start seek hitting known 268088B / 60fps banner BEFORE any baseline exists
        let coldBannerVerdict = HlsSegmentShield.evaluateSegment(
            prefixData: bannerTs,
            isComplete: false,
            expectedContentLength: HlsSegmentShield.knownBannerByteLength,
            eTag: "\"6912-41738\"",
            baselineSps: nil,
            declaredMaxFps: 24.0
        )
        if case .suspectAdSwap = coldBannerVerdict {
            check(true, "Cold-start seek banner is caught without prior baseline")
        } else {
            check(false, "Expected cold-start banner catch, got \(String(describing: coldBannerVerdict))")
        }

        // Hypothetical re-encoded banner at different byte size & arbitrary 60fps SPS
        let altBannerSps = makeSyntheticH264Sps(
            profileIdc: 77,
            levelIdc: 32,
            widthMbsMinus1: 79,
            heightMbsMinus1: 44,
            numUnits: 1000,
            timeScale: 120_000
        )
        let altBannerTs = makeSyntheticTsPrefix(sps: altBannerSps)
        let reencodedVerdict = HlsSegmentShield.evaluateSegment(
            prefixData: altBannerTs,
            isComplete: false,
            expectedContentLength: 312_000,
            eTag: "\"abc-4c2c0\"",
            baselineSps: movie720Sps,
            declaredMaxFps: 24.0
        )
        if case .suspectAdSwap = reencodedVerdict {
            check(true, "Size-independent SPS mismatch catches re-encoded mid-stream banner")
        } else {
            check(false, "Expected size-independent SPS mismatch, got \(String(describing: reencodedVerdict))")
        }

        // ABR switch to v2 (different tier baseline = nil) must NOT trigger a false-positive mismatch
        let movie1080Sps = makeSyntheticH264Sps(
            profileIdc: 77,
            levelIdc: 40,
            widthMbsMinus1: 119,
            heightMbsMinus1: 67,
            numUnits: 1001,
            timeScale: 48_000
        )
        let movie1080Ts = makeSyntheticTsPrefix(sps: movie1080Sps)
        let abrCleanVerdict = HlsSegmentShield.evaluateSegment(
            prefixData: movie1080Ts,
            isComplete: false,
            expectedContentLength: 2_200_000,
            eTag: "\"700-2191c0\"",
            baselineSps: nil,
            declaredMaxFps: 24.0
        )
        check(abrCleanVerdict == .clean(baselineSpsToRecord: movie1080Sps), "ABR switch to new tier initializes its own baseline cleanly")

        // Master playlist failover host & frame-rate extraction (before failover duplicates are stripped)
        let collapsMasterWithFailover = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,URI="https://fzgbzcajzbbb.interkh.com/a0.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover-audio-0",NAME="rus0",DEFAULT=YES,URI="https://x-bc.interkh.com/a0.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1280x534,FRAME-RATE=23.976,AUDIO="audio0"
        https://fzgbzcajzbbb.interkh.com/v1.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1280x534,FRAME-RATE=23.976,AUDIO="failover-audio-0"
        https://x-bc.interkh.com/v1.m3u8
        """
        let extractedHosts = PlaybackHlsRewriter.extractFailoverHosts(from: collapsMasterWithFailover, primaryHost: "fzgbzcajzbbb.interkh.com")
        check(extractedHosts == ["x-bc.interkh.com"], "Extracts failover CDN host from raw Collaps master")
        check(abs((PlaybackHlsRewriter.extractMaxFrameRate(from: collapsMasterWithFailover) ?? 0) - 23.976) < 0.001, "Extracts FRAME-RATE from master playlist")

        var origReq = URLRequest(url: v1SegmentUrl)
        origReq.setValue("https://api.example.com/", forHTTPHeaderField: "Referer")
        origReq.setValue("https://api.example.com", forHTTPHeaderField: "Origin")
        let switchedReq = HlsSegmentShield.buildFailoverRequest(from: origReq, failoverHost: "x-bc.interkh.com", stripRefererOrigin: false)
        check(switchedReq?.url?.absoluteString == "https://x-bc.interkh.com/hls/seg-59-v1.ts", "Failover request swaps host preserving path")
        check(switchedReq?.value(forHTTPHeaderField: "Referer") == "https://api.example.com/", "Failover request preserves Referer by default")
        check(switchedReq?.value(forHTTPHeaderField: "Cache-Control") == "no-cache", "Failover request sets Cache-Control: no-cache")
        let strippedReq = HlsSegmentShield.buildFailoverRequest(from: origReq, failoverHost: nil, stripRefererOrigin: true)
        check(strippedReq?.value(forHTTPHeaderField: "Referer") == nil && strippedReq?.value(forHTTPHeaderField: "Origin") == nil, "Stripped fallback clears Referer and Origin")

        // 11. PTS extraction, playlist timeline extraction, and clean black MPEG-TS synthesis
        let ptsTicks: UInt64 = UInt64(3662.5 * 90_000.0)
        let bannerWithPtsTs = makeSyntheticTsPrefix(sps: bannerSpsData, pts90k: ptsTicks)
        let extractedPts = HlsSegmentShield.extractFirstVideoPts90k(from: bannerWithPtsTs)
        check(extractedPts == ptsTicks, "Extracts exact 33-bit 90kHz PTS from Video PES prefix")

        let dims720 = HlsSegmentShield.resolveStreamDimensions(fromBaselineSps: movie720Sps)
        check(dims720.width == 1280 && dims720.height == 720, "Resolves dimensions from clean baseline SPS")

        for (w, h, label) in [(640, 360, "360p"), (1280, 720, "720p"), (1920, 1080, "1080p")] {
            let blackTs = HlsSegmentShield.buildBlackReplacementTs(width: w, height: h, ptsStart90k: ptsTicks, durationSeconds: 8.317)
            check(blackTs != nil && (blackTs?.count ?? 0) >= 564 && ((blackTs?.count ?? 0) % 188 == 0), "Synthesizes valid 188B-aligned black MPEG-TS for \(label)")
            if let blackTs {
                let inspected = HlsSegmentShield.inspectVideoPrefix(blackTs, isComplete: true)
                if case .videoSps(let info) = inspected {
                    check(info.width == w && info.height == h, "Black MPEG-TS \(label) parses back with \(w)x\(h)")
                } else {
                    check(false, "Black MPEG-TS \(label) failed SPS inspection: \(inspected)")
                }
                check(HlsSegmentShield.extractFirstVideoPts90k(from: blackTs) == ptsTicks, "Black MPEG-TS \(label) preserves exact replacement PTS")
                let selfVerdict = HlsSegmentShield.evaluateSegment(
                    prefixData: blackTs,
                    isComplete: true,
                    expectedContentLength: Int64(blackTs.count),
                    eTag: nil,
                    baselineSps: nil,
                    declaredMaxFps: 24.0
                )
                if case .clean = selfVerdict {
                    check(true, "Black MPEG-TS \(label) does not trigger ad-swap heuristics")
                } else {
                    check(false, "Black MPEG-TS \(label) wrongly flagged as ad: \(String(describing: selfVerdict))")
                }
            }
        }

        let sampleMediaM3u8 = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:10
        #EXTINF:8.317,
        seg-1-v1.ts?rt=abc
        #EXTINF:10.000,
        seg-2-v1.ts?rt=abc
        """
        let timeline = PlaybackHlsRewriter.extractSegmentTimeline(fromMediaPlaylist: sampleMediaM3u8)
        check(abs((timeline.durations["seg-1-v1.ts"] ?? 0) - 8.317) < 0.001, "Extracts exact segment duration from EXTINF")
        check(timeline.startPts90k["seg-2-v1.ts"] == UInt64((8.317 * 90_000.0).rounded()), "Accumulates 90kHz start offset across EXTINF")

        let embedWithDecoy = """
        var lol = ', d91c86db6bcd0d827e82="decoy00"';
        var lok = 1, d91c86db6bcd0d827e82="9dad1bc8";
        function add(o,k){ o[k]+='&'+d91c86db6bcd0d827e82; }
        """
        check(CollapsParser.extractVpToken(from: embedWithDecoy) == "9dad1bc8", "Extracts real dynamic _vp token ignoring lol decoy")

        // 12. VUI 23.976fps multi-frame black TS and Silent AAC audio shield checks
        if let black720 = HlsSegmentShield.buildBlackReplacementTs(width: 1280, height: 720, ptsStart90k: ptsTicks, durationSeconds: 10.0),
           case .videoSps(let blackInfo) = HlsSegmentShield.inspectVideoPrefix(black720, isComplete: true) {
            check(abs((blackInfo.fps ?? 0) - 23.976) < 0.05, "Synthesized VUI black TS declares 23.976fps instead of nil (got \(blackInfo.fps ?? -1))")
        } else {
            check(false, "Synthesized VUI black TS failed SPS extraction")
        }

        let a1Url = URL(string: "https://cdnr.interkh.com/hls/seg-357-a1.ts")!
        check(HlsSegmentShield.isInspectableAudioSegment(url: a1Url, isCollaps: true, rangeHeader: nil), "Audio shield activates on Collaps -a1.ts")
        check(!HlsSegmentShield.isInspectableVideoSegment(url: a1Url, isCollaps: true, rangeHeader: nil), "Video shield stays disabled for -a1.ts")
        check(HlsSegmentShield.tierKey(for: a1Url) == "a1", "Tier key groups audio tracks independently")

        for (srIdx, sr, ch, label) in [(4, 44_100, 1, "44.1k-mono"), (4, 44_100, 2, "44.1k-stereo"), (3, 48_000, 2, "48k-stereo"), (3, 48_000, 6, "48k-5.1")] {
            let silentTs = HlsSegmentShield.buildSilentAudioReplacementTs(
                sampleRateIndex: srIdx,
                channelConfig: ch,
                ptsStart90k: ptsTicks,
                durationSeconds: 10.0
            )
            check(silentTs.count >= 564 && silentTs.count % 188 == 0, "Silent AAC TS \(label) is 188B-aligned (\(silentTs.count)B)")
            // The first two packets contain PAT and PMT. Check PES framing
            // independently of inspectAudioPrefix, which ignores the PES size.
            var pesCount = 0
            var validPackets = true
            for offset in stride(from: 376, to: silentTs.count, by: 188) where silentTs[offset + 1] & 0x40 != 0 {
                pesCount += 1
                let start = offset + 5 + Int(silentTs[offset + 4])
                guard silentTs[offset + 5] & 0x10 != 0, start + 14 < offset + 188 else {
                    validPackets = false
                    break
                }
                let length = Int(silentTs[start + 4]) * 256 + Int(silentTs[start + 5])
                if length != offset + 188 - start - 6 { validPackets = false }
            }
            check(validPackets && pesCount >= 100, "Silent AAC TS \(label) carries explicit PES sizes and regular PCR")
            let inspected = HlsSegmentShield.inspectAudioPrefix(silentTs, isComplete: true)
            if case .audioAdts(let info) = inspected {
                check(info.sampleRate == sr && info.channelConfig == ch, "Silent AAC TS \(label) preserves sampleRate=\(sr) ch=\(ch)")
                check(info.firstPts90k == ptsTicks, "Silent AAC TS \(label) preserves exact PTS")
                check(info.isDigitalSilence, "Silent AAC TS \(label) is marked digital silence to avoid replay false positives")
                check(abs(info.decodedDuration - 10.0) < 0.15, "Silent AAC TS \(label) matches target 10.0s duration (got \(info.decodedDuration))")
            } else {
                check(false, "Silent AAC TS \(label) failed audio inspection: \(inspected)")
            }
        }

        // Synthesize realistic non-silence AAC TS segment (distinct non-minimal frame bytes)
        func makeSyntheticAudioTs(sampleRateIndex: Int, channelConfig: Int, pts90k: UInt64, frameCount: Int, fillByte: UInt8) -> Data {
            let raw = [UInt8](repeating: fillByte, count: 64)
            let frameLen = 7 + raw.count
            var adts = [UInt8](repeating: 0, count: frameLen)
            adts[0] = 0xFF
            adts[1] = 0xF1
            adts[2] = UInt8((1 << 6) | ((sampleRateIndex & 0x0F) << 2) | ((channelConfig >> 2) & 0x01))
            adts[3] = UInt8(((channelConfig & 0x03) << 6) | ((frameLen >> 11) & 0x03))
            adts[4] = UInt8((frameLen >> 3) & 0xFF)
            adts[5] = UInt8(((frameLen & 0x07) << 5) | 0x1F)
            adts[6] = 0xFC
            for i in 0..<raw.count { adts[7 + i] = raw[i] }

            func crc32(_ b: [UInt8]) -> UInt32 {
                var c: UInt32 = 0xFFFF_FFFF
                for x in b {
                    c ^= UInt32(x) << 24
                    for _ in 0..<8 { c = (c & 0x8000_0000) != 0 ? ((c << 1) ^ 0x04C1_1DB7) : (c << 1) }
                }
                return c
            }
            func psi(_ pid: UInt16, _ body: [UInt8]) -> Data {
                var p = [UInt8](repeating: 0xFF, count: 188)
                p[0] = 0x47; p[1] = 0x40 | UInt8((pid >> 8) & 0x1F); p[2] = UInt8(pid & 0xFF); p[3] = 0x10; p[4] = 0
                for (i, b) in body.enumerated() { p[5 + i] = b }
                let crc = crc32(body)
                let cp = 5 + body.count
                p[cp] = UInt8((crc >> 24) & 0xFF); p[cp+1] = UInt8((crc >> 16) & 0xFF); p[cp+2] = UInt8((crc >> 8) & 0xFF); p[cp+3] = UInt8(crc & 0xFF)
                return Data(p)
            }
            var out = Data()
            out.append(psi(0x0000, [0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00]))
            out.append(psi(0x1000, [0x02, 0xB0, 18, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x00, 0xF0, 0x00, 0x0F, 0xE1, 0x00, 0xF0, 0x00]))

            let t = pts90k & 0x1_FFFF_FFFF
            var pes = Data([
                0x00, 0x00, 0x01, 0xC0, 0x00, 0x00, 0x80, 0x80, 0x05,
                0x21 | UInt8((t >> 29) & 0x0E), UInt8((t >> 22) & 0xFF),
                0x01 | UInt8((t >> 14) & 0xFE), UInt8((t >> 7) & 0xFF), 0x01 | UInt8((t << 1) & 0xFE)
            ])
            for _ in 0..<frameCount { pes.append(contentsOf: adts) }
            let bytes = [UInt8](pes)
            var off = 0
            var cc: UInt8 = 0
            var first = true
            while off < bytes.count {
                var pkt = [UInt8](repeating: 0xFF, count: 188)
                pkt[0] = 0x47; pkt[1] = (first ? 0x40 : 0x00) | 0x01; pkt[2] = 0x00
                let rem = bytes.count - off
                if rem >= 184 {
                    pkt[3] = 0x10 | cc
                    for i in 0..<184 { pkt[4 + i] = bytes[off + i] }
                    off += 184
                } else {
                    let afLen = 183 - rem
                    pkt[3] = 0x30 | cc; pkt[4] = UInt8(afLen); pkt[5] = 0x00
                    for i in 0..<rem { pkt[5 + afLen + i] = bytes[off + i] }
                    off += rem
                }
                cc = (cc + 1) & 0x0F
                first = false
                out.append(contentsOf: pkt)
            }
            return out
        }

        let cleanAudioSeg = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks, frameCount: 430, fillByte: 0xA1)
        let cleanVerdict = HlsSegmentShield.evaluateAudioSegment(
            data: cleanAudioSeg,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: nil,
            knownBannerFingerprints: []
        )
        var baselineAudio: HlsAudioStreamInfo? = nil
        if case .clean(let info) = cleanVerdict, let info {
            baselineAudio = info
            check(true, "Accepts clean baseline audio segment")
        } else {
            check(false, "Expected clean audio baseline, got \(String(describing: cleanVerdict))")
        }

        // Video TS sent for -a1.ts must be blocked immediately
        let videoMaskAsAudio = makeSyntheticTsPrefix(sps: bannerSpsData, pts90k: ptsTicks)
        if case .suspectAdSwap = HlsSegmentShield.evaluateAudioSegment(
            data: videoMaskAsAudio,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ) {
            check(true, "Rejects muxed video stream delivered under -a1.ts URL")
        } else {
            check(false, "Failed to reject video stream inside audio chunk")
        }

        // ADTS sample rate change (e.g. 48kHz promo inside 44.1kHz movie track) must be rejected
        let wrongRateAudio = makeSyntheticAudioTs(sampleRateIndex: 3, channelConfig: 2, pts90k: ptsTicks, frameCount: 468, fillByte: 0xB2)
        if case .suspectAdSwap = HlsSegmentShield.evaluateAudioSegment(
            data: wrongRateAudio,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ) {
            check(true, "Rejects ADTS sample rate swap in audio segment")
        } else {
            check(false, "Failed to detect ADTS format mismatch")
        }

        // Short audio promo (e.g. 4s instead of 10s) must be rejected
        let shortAudioPromo = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks, frameCount: 170, fillByte: 0xC3)
        if case .suspectAdSwap(_, let shortInfo) = HlsSegmentShield.evaluateAudioSegment(
            data: shortAudioPromo,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ), let learnedFp = shortInfo?.payloadFingerprint {
            check(true, "Rejects short audio promo segment")
            // Once fingerprint is learned, even an equal-duration / matching-PTS jingle is blocked immediately
            let fullLengthRepeat = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks + 900_000, frameCount: 430, fillByte: 0xC3)
            if case .suspectAdSwap = HlsSegmentShield.evaluateAudioSegment(
                data: fullLengthRepeat,
                isComplete: false,
                expectedDurationSeconds: 10.0,
                expectedStartPts90k: ptsTicks + 900_000,
                baseline: baselineAudio,
                knownBannerFingerprints: [learnedFp]
            ) {
                check(true, "Rejects learned banner audio fingerprint on subsequent segments")
            } else {
                check(false, "Failed to block learned banner audio fingerprint")
            }
        } else {
            check(false, "Failed to reject short audio promo segment")
        }

        // Audio PTS jump > 3s must be rejected
        let ptsJumpAudio = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks - 5 * 90_000, frameCount: 430, fillByte: 0xD4)
        if case .suspectAdSwap = HlsSegmentShield.evaluateAudioSegment(
            data: ptsJumpAudio,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ) {
            check(true, "Rejects regressed PTS inside audio segment")
        } else {
            check(false, "Failed to detect audio PTS jump")
        }

        // 7. Extended foreign language detection and non-Russian filtering
        check(detectLanguageTag(in: "Fr. Original") == "fra", "Fr. Original must resolve to fra, not eng")
        check(detectLanguageTag(in: "German Original") == "deu", "German Original must resolve to deu")
        check(!isRussianTranslation("Fr. Original"), "Fr. Original must not count as Russian translation")
        check(!isRussianTranslation("fin3"), "fin3 ISO code must not count as Russian translation")
        check(isRussianTranslation("Дубляж Red Head Sound"), "Russian dubbing must be detected as Russian")
        check(isRussianTranslation("LostFilm"), "LostFilm must be detected as Russian")

        // 8. Cross-source studio scoring and bare-studio <-> dub matching
        check(
            voiceoverMatchScore("Red Head Sound", "(Russian) Dub (RHS)", allowBareStudioToDubFallback: true) >= 500,
            "Cross-source fallback matches bare RHS studio to explicit dubbing"
        )
        check(
            voiceoverMatchScore("HDRezka Studio", "HDrezka Studio (Дубл.)", allowBareStudioToDubFallback: true) >= 500,
            "Cross-source fallback matches bare HDRezka Studio to HDrezka dub"
        )
        let exactVsDub = [
            AllohaTranslation(id: "bare", name: "HDRezka Studio", iframeUrl: "https://ex/1", streamUrl: nil),
            AllohaTranslation(id: "dub", name: "HDrezka Studio (Дубл.)", iframeUrl: "https://ex/2", streamUrl: nil)
        ]
        check(
            bestTranslation(in: exactVsDub, preferredName: "HDRezka Studio")?.id == "bare",
            "Exact bare studio selection stays distinct from dubbing when both exist"
        )

        let suiteName = "sloosh.test.voiceover.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let rhsOnly = [
            AllohaTranslation(id: "lost", name: "LostFilm", iframeUrl: "https://ex/l", streamUrl: "https://ex/l.m3u8"),
            AllohaTranslation(id: "rhs", name: "Red Head Sound", iframeUrl: "https://ex/r", streamUrl: "https://ex/r.m3u8")
        ]
        let crossPicked = bestTranslation(
            in: rhsOnly,
            preferredName: nil,
            crossSourcePreferredName: "Дубляж Red Head Sound",
            affinityDefaults: testDefaults
        )
        check(crossPicked?.id == "rhs", "Cross-source preference Дубляж Red Head Sound resolves to bare Red Head Sound")

        // 9. Placeholder filtering and 1:1 Collaps proxy index preservation
        check(isPlaceholderAudioTrackName("delete"), "delete is treated as placeholder audio track")
        check(isPlaceholderAudioTrackName("Дорожка 4"), "Дорожка 4 is treated as placeholder audio track")
        check(!isPlaceholderAudioTrackName("TVShows"), "Real studio name TVShows is not a placeholder")
        check(
            filteredDisplayVoiceovers(from: ["Дубляж", "delete", "Дорожка 3", "Eng.Original"]) == ["Дубляж", "Eng.Original"],
            "Display filter omits placeholder tracks while preserving real voices"
        )

        let collapsMasterWithDelete = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="https://cdn.interkh.com/v/index-a1.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus1",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="ru",URI="https://cdn.interkh.com/v/index-a2.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="fin2",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="fi",URI="https://cdn.interkh.com/v/index-a3.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="eng3",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="en",URI="https://cdn.interkh.com/v/index-a4.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,AUDIO="audio0"
        https://cdn.interkh.com/v/index-v1.m3u8
        """
        let rewrittenNoDelete = PlaybackHlsRewriter.rewrite(
            master: collapsMasterWithDelete,
            voices: ["Пифагор", "LostFilm", "delete", "Eng.Original"],
            mediaId: "kp_535341",
            preferredVoiceName: "Eng.Original",
            isCollaps: true
        )
        check(!rewrittenNoDelete.contains("NAME=\"delete\"") && !rewrittenNoDelete.contains("index-a3.m3u8"), "Placeholder delete track is omitted from HLS audio group")
        check(rewrittenNoDelete.contains("NAME=\"Eng.Original\"") && rewrittenNoDelete.contains("index-a4.m3u8"), "Surrounding 1:1 track indices remain intact")
        check(rewrittenNoDelete.components(separatedBy: "\n").first(where: { $0.contains("NAME=\"Eng.Original\"") })?.contains("DEFAULT=YES") == true, "Eng.Original keeps DEFAULT=YES after placeholder omission")

        let movieWithPlaceholder = AllohaApiResult(
            title: "Test Movie",
            isSerial: false,
            movie: AllohaMovie(
                title: "Test Movie",
                iframeUrl: "https://ex/iframe",
                translations: [
                    AllohaTranslation(id: "1", name: "Пифагор", iframeUrl: "https://ex/iframe?t=1", streamUrl: "https://ex/1.m3u8"),
                    AllohaTranslation(id: "2", name: "Дорожка 2", iframeUrl: "https://ex/iframe?t=2", streamUrl: "https://ex/2.m3u8"),
                    AllohaTranslation(id: "3", name: "Eng.Original", iframeUrl: "https://ex/iframe?t=3", streamUrl: "https://ex/3.m3u8")
                ]
            ),
            seasons: []
        )
        let movieIndex = AllohaSourceAvailabilityIndex(result: movieWithPlaceholder, effectiveIsSerial: false)
        check(!movieIndex.movieNames.contains("Дорожка 2"), "Availability index hides placeholder movie tracks when real tracks exist")
        check(movieIndex.movieNames.contains("Пифагор") && movieIndex.movieNames.contains("Eng.Original"), "Availability index preserves real movie tracks")

        // 10. Adaptive VoiceoverAffinityStore memory
        VoiceoverAffinityStore.recordSelection("LostFilm", userDefaults: testDefaults)
        VoiceoverAffinityStore.recordSelection("LostFilm", userDefaults: testDefaults)
        check(
            VoiceoverAffinityStore.score(for: "LostFilm", userDefaults: testDefaults) >= VoiceoverAffinityStore.minimumAutoSelectScore,
            "Repeated manual selections reach minimum auto-select affinity score"
        )
        let affinityPool = [
            AllohaTranslation(id: "dub", name: "Дубляж", iframeUrl: "https://ex/d", streamUrl: nil),
            AllohaTranslation(id: "lf", name: "LostFilm", iframeUrl: "https://ex/l", streamUrl: nil)
        ]
        check(
            bestTranslation(in: affinityPool, preferredName: nil, crossSourcePreferredName: nil, affinityDefaults: testDefaults)?.id == "lf",
            "Learned studio affinity outranks generic Дубляж when no title history exists"
        )
        check(
            bestTranslation(in: affinityPool, preferredName: "Дубляж", crossSourcePreferredName: nil, affinityDefaults: testDefaults)?.id == "dub",
            "Explicit title preference always overrides learned studio affinity"
        )

        // 10b. Smart community voiceover consensus auto-selection
        let neutralDefaults = UserDefaults(suiteName: "sloosh.community.vo.test")!
        neutralDefaults.removePersistentDomain(forName: "sloosh.community.vo.test")
        neutralDefaults.set("Дубляж", forKey: "alloha_last_translation_name") // Old generic sticky must not block community studio pick

        let communityPool = [
            AllohaTranslation(id: "dub", name: "Дубляж", iframeUrl: "https://ex/d", streamUrl: nil),
            AllohaTranslation(id: "rhs", name: "RHS", iframeUrl: "https://ex/r", streamUrl: nil),
            AllohaTranslation(id: "cf", name: "ColdFilm", iframeUrl: "https://ex/c", streamUrl: nil),
            AllohaTranslation(id: "hd", name: "HDRezka Studio", iframeUrl: "https://ex/h", streamUrl: nil)
        ]
        check(
            bestTranslation(
                in: communityPool,
                preferredName: nil,
                crossSourcePreferredName: nil,
                affinityDefaults: neutralDefaults,
                communityPopularVoices: ["Red Head Sound"]
            )?.id == "rhs",
            "Community voiceover consensus picks normalized alias (Red Head Sound -> RHS) over passive generic dubbing"
        )
        neutralDefaults.set("ColdFilm", forKey: "alloha_last_translation_name")
        check(
            bestTranslation(
                in: communityPool,
                preferredName: nil,
                crossSourcePreferredName: nil,
                affinityDefaults: neutralDefaults,
                communityPopularVoices: ["Red Head Sound"]
            )?.id == "rhs",
            "Community consensus outranks stale global named studio when personal affinity is below threshold"
        )
        check(
            bestTranslation(
                in: communityPool,
                preferredName: nil,
                crossSourcePreferredName: nil,
                affinityDefaults: neutralDefaults,
                communityPopularVoices: []
            )?.id == "cf",
            "Global last studio remains a valid fallback when neither strong affinity nor community consensus exists"
        )
        testDefaults.set("ColdFilm", forKey: "alloha_last_translation_name")
        check(
            bestTranslation(
                in: affinityPool,
                preferredName: nil,
                crossSourcePreferredName: nil,
                affinityDefaults: testDefaults,
                communityPopularVoices: ["Дубляж"]
            )?.id == "lf",
            "Learned personal studio affinity (>= 1.2) still outranks community consensus and global key"
        )
        check(
            isGenericDubbingName("Дубляж")
                && isGenericDubbingName("Дублированный")
                && isGenericDubbingName("(Russian) Movie Dubbing")
                && isGenericDubbingName("Movie Dubbing")
                && isGenericDubbingName("Dubbing"),
            "Generic dubbing labels including Дублированный and Movie Dubbing are recognized as generic"
        )
        check(
            !isGenericDubbingName("Дубляж RHS")
                && !isGenericDubbingName("Дубляж Пифагор")
                && !isGenericDubbingName("Red Head Sound"),
            "Studio-attributed dubbing names are never treated as generic dubbing"
        )
        neutralDefaults.set("(Russian) Movie Dubbing", forKey: "alloha_last_translation_name")
        check(
            bestTranslation(
                in: communityPool,
                preferredName: nil,
                crossSourcePreferredName: nil,
                affinityDefaults: neutralDefaults,
                communityPopularVoices: ["Red Head Sound"]
            )?.id == "rhs",
            "Generic global (Russian) Movie Dubbing does not override community consensus"
        )

        // 11. AllohaRuntimeParser per-dub qualities, mirrors, AV1 (>1080p) filtering, subtitles and id_file groups
        let allohaPayload: [String: Any] = [
            "hlsSource": [
                [
                    "translation": "Eng.Original",
                    "quality": [
                        "1080": "https://cdn1.example/en_1080.m3u8 or https://cdn2.example/en_1080.m3u8"
                    ]
                ],
                [
                    "translation": "Red Head Sound",
                    "quality": [
                        "2160": "https://cdn1.example/ru_2160.m3u8",
                        "1080": "https://cdn1.example/ru_1080.m3u8 or https://cdn2.example/ru_1080.m3u8",
                        "720": "https://cdn1.example/ru_720.m3u8"
                    ]
                ]
            ],
            "subtitles": [
                [
                    "name": "Русские",
                    "url": "https://cdn1.example/sub_ru.vtt or https://cdn2.example/sub_ru.vtt"
                ]
            ]
        ]
        let payloadData = try! JSONSerialization.data(withJSONObject: allohaPayload)
        let payloadJSON = String(data: payloadData, encoding: .utf8)!
        let parsedAlloha = AllohaRuntimeParser.parsePayload(payloadJSON, baseURL: "https://alloha.example/iframe", headers: ["Referer": "https://alloha.example/"])
        check(parsedAlloha?["videoURL"] as? String == "https://cdn1.example/ru_1080.m3u8", "Russian track <= 1080p is selected as default Alloha videoURL")
        let defaultQualities = parsedAlloha?["qualityVariants"] as? [[String: Any]] ?? []
        check(defaultQualities.count == 2, "Per-dub quality variants isolate active dub (1080p, 720p) and strip 2160p AV1")
        let mirrorsByUrl = parsedAlloha?["mirrorUrlsByUrl"] as? [String: [String]] ?? [:]
        check(mirrorsByUrl["https://cdn1.example/ru_1080.m3u8"] == ["https://cdn2.example/ru_1080.m3u8"], "Alloha 'or' CDN mirror URLs are preserved in mirrorUrlsByUrl")
        let parsedSubs = parsedAlloha?["subtitles"] as? [[String: Any]] ?? []
        check(parsedSubs.first?["url"] as? String == "https://cdn1.example/sub_ru.vtt", "Alloha 'or' subtitle URL list splits cleanly")

        let fileListHtml = """
        <script>const fileList = JSON.parse('{"active":{"id":255873,"id_translation":234},"all":{"1":{"1":{"t234":{"id":255873,"translation":"LostFilm"},"t389":{"id":255874,"id_file":255873,"translation":"NewStudio"},"t199":{"id":999001,"translation":"Jaskier"}}}}}');</script>
        """
        let groupInfo = AllohaRuntimeParser.extractFileGroupInfo(from: fileListHtml)
        check(groupInfo?.activeGroupId == "255873", "extractFileGroupInfo extracts active group id")
        check(groupInfo?.groupsByTranslationId["234"] == "255873" && groupInfo?.groupsByTranslationId["389"] == "255873", "Translations sharing id_file map to identical file group")
        check(groupInfo?.groupsByTranslationId["199"] == "999001", "Separate encode maps to distinct file group")

        // 12. Compact subtitle badges for player controls
        check(PlaybackSubtitle(url: "u1", label: "Русские", lang: "ru").shortBadge == "RU", "Russian subtitle short badge must be RU")
        check(PlaybackSubtitle(url: "u2", label: "Русские (форсированные)", lang: "ru").shortBadge == "Форс", "Forced subtitle short badge must be Форс")
        check(PlaybackSubtitle(url: "u3", label: "English [CC]", lang: "en-US").shortBadge == "EN", "English locale subtitle resolves to EN")
        check(PlaybackSubtitle(url: "u4", label: "Українські", lang: "ukr").shortBadge == "UA", "Ukrainian subtitle resolves to UA")
        check(PlaybackSubtitle(url: "u5", label: "Немецкие", lang: "").shortBadge == "DE", "German label without lang code resolves to DE")
        check(PlaybackSubtitle(url: "u6", label: "SDH", lang: "").shortBadge == "SDH", "Short uppercase ASCII subtitle label stays SDH")
        check(PlaybackSubtitle(url: "u7", label: "Комментарии", lang: "").shortBadge == "Вкл", "Generic unmapped subtitle label falls back cleanly to Вкл")

        // 13. Stricter 0.78 audio promo duration threshold & non-TS probe classification
        let mediumShortAudio = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks, frameCount: 280, fillByte: 0xE5)
        if case .suspectAdSwap = HlsSegmentShield.evaluateAudioSegment(
            data: mediumShortAudio,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ) {
            check(true, "Rejects ~6.5s promo audio inside 10s segment with 0.78 threshold")
        } else {
            check(false, "Failed to reject ~6.5s promo audio inside 10s segment")
        }

        let cleanRealAudio = makeSyntheticAudioTs(sampleRateIndex: 4, channelConfig: 2, pts90k: ptsTicks, frameCount: 430, fillByte: 0xE6)
        if case .clean = HlsSegmentShield.evaluateAudioSegment(
            data: cleanRealAudio,
            isComplete: true,
            expectedDurationSeconds: 10.0,
            expectedStartPts90k: ptsTicks,
            baseline: baselineAudio,
            knownBannerFingerprints: []
        ) {
            check(true, "Normal 9.98s audio segment inside 10s playlist passes cleanly")
        } else {
            check(false, "False positive rejecting valid 9.98s audio segment")
        }

        let shortHtml = Data("<html>403 Forbidden</html>".utf8)
        check(
            HlsSegmentShield.evaluateSegment(
                prefixData: shortHtml,
                isComplete: false,
                expectedContentLength: nil,
                eTag: nil,
                baselineSps: nil,
                declaredMaxFps: 24.0
            ) == nil,
            "Truncated <188B probe payload stays pending (nil) instead of clean"
        )
        let fullHtmlError = Data(String(repeating: "<html>403 Forbidden error page</html>", count: 8).utf8)
        check(
            HlsSegmentShield.inspectVideoPrefix(fullHtmlError, isComplete: false) == .notTransportStream,
            "HTML error probe payload >=188B is classified as notTransportStream"
        )

        // 14. Alloha split playlist_hash / edge_hash / Authorizations header policy, cross-origin wrapper & autoplay
        let rawIframe = URL(string: "https://player.example/?token_movie=abc&translation=66")!
        let autoplayIframe = AllohaStreamHeaderPolicy.iframeURLWithAutoplay(rawIframe)
        check(autoplayIframe.absoluteString.contains("autoplay=1"), "iframeURLWithAutoplay appends autoplay=1 when missing")
        check(autoplayIframe.absoluteString.contains("token_movie=abc") && autoplayIframe.absoluteString.contains("translation=66"), "iframeURLWithAutoplay preserves existing query parameters")

        let zeroAutoplay = URL(string: "https://player.example/?token_movie=abc&autoplay=0")!
        let upgradedAutoplay = AllohaStreamHeaderPolicy.iframeURLWithAutoplay(zeroAutoplay)
        check(upgradedAutoplay.absoluteString.contains("autoplay=1") && !upgradedAutoplay.absoluteString.contains("autoplay=0"), "iframeURLWithAutoplay upgrades autoplay=0 to autoplay=1")

        let wrapperForBalancer = AllohaStreamHeaderPolicy.crossOriginWrapperBaseURL(for: rawIframe)
        check(wrapperForBalancer.scheme == "https" && wrapperForBalancer.host != rawIframe.host, "crossOriginWrapperBaseURL uses a strictly cross-origin HTTPS host for balancer iframes")
        let sameNameIframe = URL(string: "https://sloosh.app/?token_movie=abc")!
        let wrapperForSameName = AllohaStreamHeaderPolicy.crossOriginWrapperBaseURL(for: sameNameIframe)
        check(wrapperForSameName.scheme == "https" && wrapperForSameName.host != sameNameIframe.host, "crossOriginWrapperBaseURL avoids same-origin even if iframe host is sloosh.app")

        let partialHeaders = [
            "referer": "https://player.example/",
            "authorizations": "Bearer guard_token_1",
            AllohaStreamHeaderPolicy.playlistControlKey: "pl_hash_1"
        ]
        let partialReady = AllohaStreamHeaderPolicy.authReadiness(for: partialHeaders)
        check(partialReady.hasPlaylistAuth && partialReady.hasBearerAuth && !partialReady.hasSegmentControl && !partialReady.hasFullAuth, "Playlist-only auth is recognized as partial until WS edge_hash arrives")

        let missingBearerHeaders = [
            "referer": "https://player.example/",
            AllohaStreamHeaderPolicy.playlistControlKey: "pnc_hash_1",
            AllohaStreamHeaderPolicy.segmentControlKey: "edge_hash_1"
        ]
        let missingBearerReady = AllohaStreamHeaderPolicy.authReadiness(for: missingBearerHeaders)
        check(missingBearerReady.hasSegmentControl && missingBearerReady.hasPlaylistControl && !missingBearerReady.hasBearerAuth && !missingBearerReady.hasFullAuth, "edge_hash + pnc without Authorizations Bearer stays partial until xhrSetup fires")

        let fullHeaders = [
            "referer": "https://player.example/",
            "origin": "https://player.example",
            "authorizations": "Bearer guard_token_1",
            "accepts-controls": "edge_hash_1",
            "borth": "internal_bnsi_sig",
            "content-type": "application/x-www-form-urlencoded",
            "x-requested-with": "XMLHttpRequest",
            AllohaStreamHeaderPolicy.playlistControlKey: "pl_hash_1",
            AllohaStreamHeaderPolicy.segmentControlKey: "edge_hash_1",
            "x-neo-config-ttl": "180"
        ]
        let fullReady = AllohaStreamHeaderPolicy.authReadiness(for: fullHeaders)
        check(fullReady.hasPlaylistAuth && fullReady.hasSegmentControl && fullReady.hasBearerAuth && fullReady.hasFullAuth, "Combined playlist + segment + Bearer auth reports full readiness")

        let playlistEffective = AllohaStreamHeaderPolicy.effectiveHeaders(from: fullHeaders, isPlaylist: true)
        check(playlistEffective["Accepts-Controls"] == "pl_hash_1", "Playlist requests route playlist_hash to Accepts-Controls")
        check(playlistEffective["authorizations"] == "Bearer guard_token_1", "Playlist requests preserve Authorizations Bearer header")
        check(!playlistEffective.keys.contains(where: { ["borth", "content-type", "x-requested-with"].contains($0.lowercased()) }), "Playlist headers strip internal /bnsi AJAX headers (borth, content-type, x-requested-with)")
        check(!playlistEffective.keys.contains(where: { $0.lowercased().hasPrefix("x-sloosh-") || $0.lowercased().hasPrefix("x-neo-") }), "Playlist headers strip internal x-sloosh/x-neo keys")

        let segmentEffective = AllohaStreamHeaderPolicy.effectiveHeaders(from: fullHeaders, isPlaylist: false)
        check(segmentEffective["Accepts-Controls"] == "edge_hash_1", "Segment requests route edge_hash to Accepts-Controls")
        check(segmentEffective["authorizations"] == "Bearer guard_token_1", "Segment requests preserve Authorizations Bearer header")
        check(!segmentEffective.keys.contains(where: { $0.lowercased().hasPrefix("x-sloosh-") || $0.lowercased().hasPrefix("x-neo-") }), "Segment headers strip internal x-sloosh/x-neo keys")

        let legacyHeaders = ["accepts-controls": "legacy_ctrl_1", "referer": "https://player.example/"]
        check(AllohaStreamHeaderPolicy.effectiveHeaders(from: legacyHeaders, isPlaylist: true)["Accepts-Controls"] == "legacy_ctrl_1", "Legacy single accepts-controls falls back cleanly for playlists")
        check(AllohaStreamHeaderPolicy.effectiveHeaders(from: legacyHeaders, isPlaylist: false)["Accepts-Controls"] == "legacy_ctrl_1", "Legacy single accepts-controls falls back cleanly for segments")

        // 15. Alloha live WebSocket edge session config, keepalive protocol, and parser extraction
        let bnsiWithEdge: [String: Any] = [
            "pnr": "wss://player.example/ws/",
            "pnk": "sid_token_123+abc",
            "pnw": 90,
            "pnc": ["pl_tok_1", "pl_tok_2"],
            "hlsSource": [
                [
                    "label": "(Russian) Дубляж",
                    "audioId": 2,
                    "quality": [
                        "1080": "https://cdn.example/1080/master.m3u8"
                    ]
                ]
            ]
        ]
        let bnsiEdgeData = try! JSONSerialization.data(withJSONObject: bnsiWithEdge)
        let bnsiEdgeJSON = String(data: bnsiEdgeData, encoding: .utf8)!
        let parsedEdge = AllohaRuntimeParser.parsePayload(
            bnsiEdgeJSON,
            baseURL: "https://player.example/",
            headers: ["origin": "https://player.example", "user-agent": "TestUA/1.0"]
        )
        let parsedEdgeDict = parsedEdge?["edgeSession"] as? [String: Any]
        let parsedVariants = parsedEdge?["audioVariants"] as? [[String: Any]]
        check(parsedEdgeDict?["wsUrl"] as? String == "wss://player.example/ws/", "parsePayload extracts pnr WebSocket URL into edgeSession")
        check(parsedEdgeDict?["sid"] as? String == "sid_token_123+abc", "parsePayload extracts pnk sid into edgeSession")
        check((parsedEdgeDict?["playlistControls"] as? [String])?.count == 2, "parsePayload extracts pnc playlist controls array")
        check(parsedVariants?.first?["audioId"] as? String == "2", "parsePayload preserves audioId on each audioVariant")

        let edgeCfg = AllohaEdgeSessionConfig(
            dictionary: parsedEdgeDict,
            headers: ["origin": "https://player.example", "user-agent": "TestUA/1.0"],
            resolution: "1080p",
            trackId: parsedVariants?.first?["audioId"] as? String
        )
        check(edgeCfg != nil, "AllohaEdgeSessionConfig initializes from parsed edgeSession dictionary")
        check(edgeCfg?.resolution == "1080" && edgeCfg?.trackId == "2", "AllohaEdgeSessionConfig normalizes resolution digits and keeps trackId")
        let wsUrlStr = edgeCfg?.websocketURL(nowMs: 1_700_000_000_000)?.absoluteString ?? ""
        check(wsUrlStr.contains("wss://player.example/ws/?") && wsUrlStr.contains("v=2.1") && wsUrlStr.contains("t=1700000000000"), "websocketURL constructs v=2.1 query with sid and timestamp")
        check(edgeCfg?.nextRefreshDelaySeconds(ttlSeconds: 60) == 42, "nextRefreshDelaySeconds schedules refresh 18s before 60s TTL expiry")
        check(edgeCfg?.nextRefreshDelaySeconds(ttlSeconds: 120) == 72, "nextRefreshDelaySeconds respects pnw (90s) bound when smaller than TTL")

        let startMsg = AllohaEdgeSessionConfig.makePlaybackMessageJSON(
            type: "playback_start",
            currentTime: 676.9,
            resolution: "720p",
            trackId: "2",
            nowMs: 1_700_000_000_000
        ) ?? ""
        check(startMsg.contains("\"type\":\"playback_start\"") && startMsg.contains("\"resolution\":\"720\"") && startMsg.contains("\"track_id\":\"2\"") && startMsg.contains("\"current_time\":676"), "makePlaybackMessageJSON encodes Alloha WS playback_start payload")

        let parsedUpdate = AllohaEdgeSessionConfig.parseConfigUpdate(from: "{\"type\":\"config_update\",\"edge_hash\":\"edge_new_99\",\"ttl\":60,\"ts\":123}")
        check(parsedUpdate?.edgeHash == "edge_new_99" && parsedUpdate?.ttlSeconds == 60 && parsedUpdate?.playlistHash == nil, "parseConfigUpdate extracts edge_hash and ttl from WS config_update")
        check(AllohaEdgeSessionConfig.parseConfigUpdate(from: "{\"type\":\"ping\"}") == nil, "parseConfigUpdate ignores non-config_update WS frames")

        // 16. Generic dubbing ("Дублированный" <-> "(Russian) Movie Dubbing") vs studio-branded dubs ("(Russian) DUB (WinMedia)", unlisted studios)
        check(normalizedAllohaTranslationName("(Russian) Movie Dubbing") == "Дубляж", "Movie Dubbing normalizes to generic Дубляж")
        check(allohaTranslationNamesMatch("(Russian) Movie Dubbing", "Дублированный", exactOnly: false), "Generic Movie Dubbing matches Дублированный")
        check(!allohaTranslationNamesMatch("(Russian) DUB (WinMedia)", "Дублированный", exactOnly: false), "Studio-branded WinMedia dub must NOT match generic Дублированный")
        check(!allohaTranslationNamesMatch("Дубляж НеизвестнаяСтудия", "Дублированный", exactOnly: false), "Unlisted studio dub must NOT match generic Дублированный")
        check(!allohaTranslationNamesMatch("Дубляж СтудияАльфа", "Дубляж СтудияБета", exactOnly: false), "Two distinct unlisted studio dubs must NOT match each other")
        check(allohaTranslationNamesMatch("(Russian) DUB (WinMedia)", "Дубляж WinMedia", exactOnly: false), "WinMedia dub matches Дубляж WinMedia")

        let kp6712328Variants: [[String: Any]] = [
            ["title": "(Russian) Movie Dubbing", "url": "https://cdn.test/movie_dub.m3u8", "audioId": "1", "isDefault": true],
            ["title": "(Russian) DUB (WinMedia)", "url": "https://cdn.test/winmedia.m3u8", "audioId": "2", "isDefault": false],
            ["title": "(Russian) MVO | HDrezka Studio", "url": "https://cdn.test/hdrezka_mvo.m3u8", "audioId": "3", "isDefault": false],
            ["title": "(Russian) DUB | HDrezka Studio | 18+", "url": "https://cdn.test/hdrezka_dub.m3u8", "audioId": "5", "isDefault": false],
            ["title": "(English) 6", "url": "https://cdn.test/eng.m3u8", "audioId": "6", "isDefault": false]
        ]
        let matchedGenericDub = findMatchingAudioVariant(in: kp6712328Variants, for: "Дублированный", isDedicatedIframe: true)
        check(matchedGenericDub?["url"] as? String == "https://cdn.test/movie_dub.m3u8", "Дублированный selects (Russian) Movie Dubbing instead of WinMedia")
        let matchedWinMedia = findMatchingAudioVariant(in: kp6712328Variants, for: "Дубляж WinMedia", isDedicatedIframe: true)
        check(matchedWinMedia?["url"] as? String == "https://cdn.test/winmedia.m3u8", "Дубляж WinMedia selects (Russian) DUB (WinMedia)")
        let matchedHdrezkaDub = findMatchingAudioVariant(in: kp6712328Variants, for: "Дубляж HDrezka Studio", isDedicatedIframe: true)
        check(matchedHdrezkaDub?["url"] as? String == "https://cdn.test/hdrezka_dub.m3u8", "Дубляж HDrezka Studio selects DUB HDrezka instead of MVO")
        let matchedMissingStudio = findMatchingAudioVariant(in: kp6712328Variants, for: "Дубляж ОтсутствующаяСтудия", isDedicatedIframe: true)
        check(matchedMissingStudio == nil, "Missing unlisted studio dub returns nil on dedicated iframe so PlayerView re-resolves its iframe")

        // 17. Alloha playback resilience policy (adaptive buffer, HTTP retries, WS guards, stall ladder)
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .wifi, isLowPowerMode: false, isLocal: false) == 35.0,
            "Wi-Fi adaptive forward buffer targets 35s"
        )
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .cellular, isLowPowerMode: false, isLocal: false) == 25.0,
            "Cellular adaptive forward buffer targets 25s"
        )
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .constrained, isLowPowerMode: false, isLocal: false) == 12.0,
            "Constrained network forward buffer caps at 12s"
        )
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .wifi, isLowPowerMode: true, isLocal: false) == 12.0,
            "Low Power Mode caps forward buffer at 12s"
        )
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .offline, isLowPowerMode: false, isLocal: false) == 0.0,
            "Offline state uses 0s forward buffer"
        )
        check(
            AllohaPlaybackResiliencePolicy.preferredForwardBufferDuration(tier: .wifi, isLowPowerMode: false, isLocal: true) == 0.0,
            "Local playback uses 0s forward buffer"
        )

        for code in [408, 429, 500, 502, 503, 504] {
            check(AllohaPlaybackResiliencePolicy.isRetryableHTTPStatus(code), "HTTP \(code) is retryable on failover socket")
        }
        for code in [200, 400, 403, 404, 410] {
            check(!AllohaPlaybackResiliencePolicy.isRetryableHTTPStatus(code), "HTTP \(code) is not blindly retried as transient")
        }

        check(
            !AllohaPlaybackResiliencePolicy.shouldReuseCachedEdgeHash(
                latestHash: "hash_bad",
                tokensReceivedCount: 2,
                tokenAgeSeconds: 0.3,
                rejectedHash: "hash_bad"
            ),
            "shouldReuseCachedEdgeHash rejects exact hash that just failed with 403"
        )
        check(
            AllohaPlaybackResiliencePolicy.shouldReuseCachedEdgeHash(
                latestHash: "hash_new",
                tokensReceivedCount: 2,
                tokenAgeSeconds: 0.4,
                rejectedHash: "hash_bad"
            ),
            "shouldReuseCachedEdgeHash reuses distinct fresh hash within 1.5s"
        )
        check(
            !AllohaPlaybackResiliencePolicy.shouldReuseCachedEdgeHash(
                latestHash: "hash_old",
                tokensReceivedCount: 2,
                tokenAgeSeconds: 1.6,
                rejectedHash: "hash_bad"
            ),
            "shouldReuseCachedEdgeHash does not reuse hashes older than 1.5s"
        )

        check(
            !AllohaPlaybackResiliencePolicy.shouldForceReconnectOnRefreshRequest(isSocketOpen: true, hasInFlightConnect: false, connectAgeSeconds: 0),
            "Open WS sends playback_start without force reconnect"
        )
        check(
            !AllohaPlaybackResiliencePolicy.shouldForceReconnectOnRefreshRequest(isSocketOpen: false, hasInFlightConnect: true, connectAgeSeconds: 1.2),
            "Fresh in-flight WS handshake (<4s) is not killed by forceReconnect"
        )
        check(
            AllohaPlaybackResiliencePolicy.shouldForceReconnectOnRefreshRequest(isSocketOpen: false, hasInFlightConnect: true, connectAgeSeconds: 4.5),
            "Hung WS handshake (>=4s) triggers forceReconnect"
        )
        check(
            AllohaPlaybackResiliencePolicy.shouldForceReconnectOnRefreshRequest(isSocketOpen: false, hasInFlightConnect: false, connectAgeSeconds: .infinity),
            "Missing WS task triggers forceReconnect"
        )

        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 20.0,
                secondsSinceLastProxyTransfer: 20.0,
                bufferGrew: false,
                isConnected: false,
                stage1Sent: false,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .wait,
            "Offline stall waits instead of thrashing reloads"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 20.0,
                secondsSinceLastProxyTransfer: 2.0,
                bufferGrew: true,
                isConnected: true,
                stage1Sent: false,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .wait,
            "Stall waits smoothly while AVPlayer buffer is growing"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 16.0,
                secondsSinceLastProxyTransfer: 2.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: false,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .wait,
            "Slow-network active proxy transfer (<6s) prevents premature reload at 16s"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 5.5,
                secondsSinceLastProxyTransfer: 8.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: false,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .nudgeEdgeAndPlay,
            "Stall >=5s with idle proxy triggers stage 1 WS nudge + play"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 12.5,
                secondsSinceLastProxyTransfer: 12.5,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: true,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .forceReconnectEdgeAndPlay,
            "Stall >=12s on Primary with idle proxy triggers stage 2 WS force-reconnect"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 18.5,
                secondsSinceLastProxyTransfer: 12.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: true,
                stage2Sent: true,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .switchMirror,
            "Dead proxy >=18s on Primary tries CDN mirror before full WebView reload"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 18.5,
                secondsSinceLastProxyTransfer: 12.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: true,
                stage2Sent: true,
                hasMirrorAvailable: false,
                isCollaps: false
            ) == .fullReload,
            "Dead proxy >=18s without mirror falls back to fullReload"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 36.0,
                secondsSinceLastProxyTransfer: 2.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: true,
                stage2Sent: true,
                hasMirrorAvailable: true,
                isCollaps: false
            ) == .switchMirror,
            "Hard 35s stall ceiling with zero buffer growth recovers even if proxy trickled"
        )
        check(
            AllohaPlaybackResiliencePolicy.stallDecision(
                stallElapsed: 18.5,
                secondsSinceLastProxyTransfer: 12.0,
                bufferGrew: false,
                isConnected: true,
                stage1Sent: true,
                stage2Sent: false,
                hasMirrorAvailable: true,
                isCollaps: true
            ) == .fullReload,
            "Backup stream skips Primary WS reconnect and mirror switch, falling straight to fullReload"
        )

        // 18. Voiceover switch session identity, live runtime auth readiness, pnc rotation, and 403 escalation
        let staticPncOnlyHeaders = [
            "referer": "https://player.example/",
            AllohaStreamHeaderPolicy.playlistControlKey: "pnc_static_0"
        ]
        check(
            !AllohaStreamHeaderPolicy.hasLiveRuntimeAuth(for: staticPncOnlyHeaders),
            "Static pnc[0] from /bnsi/ JSON alone must NOT count as live runtime auth"
        )
        check(
            AllohaStreamHeaderPolicy.hasLiveRuntimeAuth(for: partialHeaders),
            "Captured Authorizations Bearer counts as live runtime auth"
        )
        check(
            AllohaStreamHeaderPolicy.hasLiveRuntimeAuth(for: missingBearerHeaders),
            "Captured WS edge_hash counts as live runtime auth"
        )
        check(
            !AllohaStreamHeaderPolicy.shouldCacheResolvedHeaders(staticPncOnlyHeaders, hasEdgeSession: true),
            "Partial edge-session resolve without edge_hash/Authorizations must never be cached in iframeCache"
        )
        check(
            AllohaStreamHeaderPolicy.shouldCacheResolvedHeaders(fullHeaders, hasEdgeSession: true),
            "Full edge-session resolve (edge + plCtrl + Bearer) is cacheable"
        )
        check(
            AllohaStreamHeaderPolicy.shouldCacheResolvedHeaders(staticPncOnlyHeaders, hasEdgeSession: false),
            "Non-edge stream with playlist control headers remains cacheable"
        )

        let cfgUa1 = AllohaEdgeSessionConfig(
            wsURL: "wss://player.example/ws/",
            sid: "sid_same",
            refreshSeconds: 90,
            playlistControls: ["pnc_0", "pnc_1", "pnc_2"],
            origin: "https://player.example",
            userAgent: "Safari/17.0",
            resolution: "1080p",
            trackId: "7"
        )
        let cfgUa2 = AllohaEdgeSessionConfig(
            wsURL: "wss://player.example/ws/",
            sid: "sid_same",
            refreshSeconds: 90,
            playlistControls: ["pnc_0", "pnc_1", "pnc_2"],
            origin: "https://player.example",
            userAgent: "Chrome/133.0",
            resolution: "1080p",
            trackId: "4"
        )
        let cfgSid2 = AllohaEdgeSessionConfig(
            wsURL: "wss://player.example/ws/",
            sid: "sid_voiceover_2",
            refreshSeconds: 90,
            playlistControls: ["pnc_a", "pnc_b"],
            origin: "https://player.example",
            userAgent: "Safari/17.0",
            resolution: "1080p",
            trackId: "4"
        )
        check(
            cfgUa1.sessionIdentity != cfgUa2.sessionIdentity,
            "sessionIdentity must distinguish rotated User-Agent across resolves so WS reconnects with matching UA"
        )
        check(
            cfgUa1.sessionIdentity != cfgSid2.sessionIdentity,
            "sessionIdentity must distinguish fresh voiceover iframe sid so WS restarts cleanly"
        )

        let pncPool = ["pnc_0", "pnc_1", "pnc_2"]
        let rotatedAfterReject = AllohaPlaybackResiliencePolicy.nextPlaylistControl(
            in: pncPool,
            currentIndex: 0,
            rejectedControl: "pnc_1"
        )
        check(
            rotatedAfterReject?.token == "pnc_2" && rotatedAfterReject?.nextIndex == 2,
            "nextPlaylistControl skips exact rejectedControl and advances to next unused pnc token"
        )
        let rotatedWrap = AllohaPlaybackResiliencePolicy.nextPlaylistControl(
            in: pncPool,
            currentIndex: 2,
            rejectedControl: "pnc_2"
        )
        check(
            rotatedWrap?.token == "pnc_0" && rotatedWrap?.nextIndex == 0,
            "nextPlaylistControl wraps cleanly to index 0 when advancing past last pnc entry"
        )
        let singlePnc = AllohaPlaybackResiliencePolicy.nextPlaylistControl(
            in: ["only_token"],
            currentIndex: 0,
            rejectedControl: "only_token"
        )
        check(
            singlePnc?.token == "only_token" && singlePnc?.nextIndex == 0,
            "nextPlaylistControl degrades safely on single-token pnc list"
        )
        check(
            AllohaPlaybackResiliencePolicy.nextPlaylistControl(in: [], currentIndex: 0, rejectedControl: nil) == nil,
            "nextPlaylistControl returns nil for empty pnc list"
        )

        check(
            !AllohaPlaybackResiliencePolicy.shouldEscalate403ToFullReResolve(
                isCollaps: false,
                hasIframeUrl: true,
                hasAutoFullReResolved: false,
                failedMirrorsCount: 0,
                hasUntriedMirror: true
            ),
            "First HTTP 403 tries an untried CDN mirror before full iframe re-resolve"
        )
        check(
            AllohaPlaybackResiliencePolicy.shouldEscalate403ToFullReResolve(
                isCollaps: false,
                hasIframeUrl: true,
                hasAutoFullReResolved: false,
                failedMirrorsCount: 1,
                hasUntriedMirror: true
            ),
            "Second HTTP 403 after mirror failure escalates immediately to full fresh iframe re-resolve"
        )
        check(
            AllohaPlaybackResiliencePolicy.shouldEscalate403ToFullReResolve(
                isCollaps: false,
                hasIframeUrl: true,
                hasAutoFullReResolved: false,
                failedMirrorsCount: 0,
                hasUntriedMirror: false
            ),
            "HTTP 403 with no mirrors available escalates immediately to full fresh iframe re-resolve"
        )
        check(
            !AllohaPlaybackResiliencePolicy.shouldEscalate403ToFullReResolve(
                isCollaps: true,
                hasIframeUrl: true,
                hasAutoFullReResolved: false,
                failedMirrorsCount: 1,
                hasUntriedMirror: false
            ),
            "Backup stream never triggers Primary iframe 403 escalation"
        )
        check(
            !AllohaPlaybackResiliencePolicy.shouldEscalate403ToFullReResolve(
                isCollaps: false,
                hasIframeUrl: true,
                hasAutoFullReResolved: true,
                failedMirrorsCount: 1,
                hasUntriedMirror: false
            ),
            "403 escalation respects one-time hasAutoFullReResolved budget to avoid infinite loops"
        )

        print("PASS: \(count) playback voiceover and ad-filtering tests")
    }

    private static func hexToData(_ hex: String) -> Data {
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                data.append(byte)
            }
            idx = next
        }
        return data
    }

    private static func makeSyntheticH264Sps(
        profileIdc: Int,
        levelIdc: Int,
        widthMbsMinus1: Int,
        heightMbsMinus1: Int,
        numUnits: UInt32,
        timeScale: UInt32
    ) -> Data {
        var bits: [UInt8] = []
        func pushBit(_ b: Int) { bits.append(UInt8(b & 1)) }
        func pushBits(_ v: UInt32, _ count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                pushBit(Int((v >> shift) & 1))
            }
        }
        func pushUE(_ value: Int) {
            let code = value + 1
            let bitLen = Int.bitWidth - code.leadingZeroBitCount
            for _ in 0..<(bitLen - 1) { pushBit(0) }
            pushBits(UInt32(code), bitLen)
        }

        pushBits(UInt32(profileIdc), 8)
        pushBits(0x40, 8) // constraint flags
        pushBits(UInt32(levelIdc), 8)
        pushUE(0) // seq_parameter_set_id
        pushUE(0) // log2_max_frame_num_minus4
        pushUE(0) // pic_order_cnt_type
        pushUE(0) // log2_max_pic_order_cnt_lsb_minus4
        pushUE(4) // max_num_ref_frames
        pushBit(0) // gaps_in_frame_num_value_allowed_flag
        pushUE(widthMbsMinus1)
        pushUE(heightMbsMinus1)
        pushBit(1) // frame_mbs_only_flag
        pushBit(1) // direct_8x8_inference_flag
        pushBit(0) // frame_cropping_flag
        pushBit(1) // vui_parameters_present_flag
        pushBit(0) // aspect_ratio_info_present_flag
        pushBit(0) // overscan_info_present_flag
        pushBit(0) // video_signal_type_present_flag
        pushBit(0) // chroma_loc_info_present_flag
        pushBit(1) // timing_info_present_flag
        pushBits(numUnits, 32)
        pushBits(timeScale, 32)
        pushBit(1) // fixed_frame_rate_flag
        pushBit(1) // rbsp_stop_one_bit
        while bits.count % 8 != 0 { pushBit(0) }

        var rbsp = Data()
        for idx in stride(from: 0, to: bits.count, by: 8) {
            var byte: UInt8 = 0
            for b in 0..<8 {
                byte = (byte << 1) | bits[idx + b]
            }
            rbsp.append(byte)
        }

        // Insert H.264 emulation prevention byte 0x03 where needed so parseH264Sps recovers exact RBSP
        var nal = Data([0x67])
        var zeroRun = 0
        for byte in rbsp {
            if zeroRun >= 2 && byte <= 0x03 {
                nal.append(0x03)
                zeroRun = 0
            }
            nal.append(byte)
            zeroRun = (byte == 0) ? (zeroRun + 1) : 0
        }
        return nal
    }

    private static func makeSyntheticTsPrefix(sps: Data, pts90k: UInt64 = 90_000) -> Data {
        func padPacket(_ bytes: [UInt8]) -> Data {
            var pkt = bytes
            if pkt.count < 188 {
                pkt.append(contentsOf: repeatElement(UInt8(0xFF), count: 188 - pkt.count))
            } else if pkt.count > 188 {
                pkt = Array(pkt.prefix(188))
            }
            return Data(pkt)
        }

        // Packet 0: PAT -> PMT on PID 0x1000
        let pat = padPacket([
            0x47, 0x40, 0x00, 0x10,
            0x00, // pointer_field
            0x00, 0xB0, 0x0D, // PAT table_id=0x00, section_length=13
            0x00, 0x01, 0xC1, 0x00, 0x00,
            0x00, 0x01, 0xF0, 0x00, // program 1 -> PID 0x1000
            0x00, 0x00, 0x00, 0x00
        ])

        // Packet 1: PMT on PID 0x1000 -> H.264 video (0x1B) on PID 0x0100
        let pmt = padPacket([
            0x47, 0x50, 0x00, 0x10,
            0x00, // pointer_field
            0x02, 0xB0, 0x12, // PMT table_id=0x02, section_length=18
            0x00, 0x01, 0xC1, 0x00, 0x00,
            0xE1, 0x00, // PCR PID
            0xF0, 0x00, // program_info_length = 0
            0x1B, 0xE1, 0x00, 0xF0, 0x00, // H.264 elementary PID 0x0100
            0x00, 0x00, 0x00, 0x00
        ])

        // Packet 2: Video PES with 5-byte PTS followed by complete Annex-B SPS + terminating PPS start code
        let t = pts90k & 0x1_FFFF_FFFF
        var vid: [UInt8] = [
            0x47, 0x41, 0x00, 0x10,
            0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05,
            0x21 | UInt8((t >> 29) & 0x0E),
            UInt8((t >> 22) & 0xFF),
            0x01 | UInt8((t >> 14) & 0xFE),
            UInt8((t >> 7) & 0xFF),
            0x01 | UInt8((t << 1) & 0xFE),
            0x00, 0x00, 0x00, 0x01 // SPS start code
        ]
        vid.append(contentsOf: sps)
        vid.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80]) // terminating PPS NAL

        var stream = Data()
        stream.append(pat)
        stream.append(pmt)
        stream.append(padPacket(vid))
        return stream
    }
}
