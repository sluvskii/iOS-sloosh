import Foundation

@main
struct SlooshCacheAndErrorTests {
    private struct SampleRecord: Codable, Equatable {
        let id: String
        let title: String
        let count: Int
    }

    static func main() async {
        var checks = 0
        func check(_ condition: Bool, _ description: String) {
            precondition(condition, description)
            checks += 1
        }

        let healthyProbe = MoviesApiHostHealthTracker.isHealthyProbeResponse
        check(healthyProbe(Data(#"{"status":"ok","redis":"degraded"}"#.utf8)), "API is available without Redis")
        check(!healthyProbe(Data("<html>Unavailable</html>".utf8)), "HTML must not end cooldown")
        check(!healthyProbe(Data(#"{"status":"error"}"#.utf8)), "unhealthy API")
        let failOver = MoviesApiHostHealthTracker.shouldFailOverAfterDecodeFailure
        check(failOver("GET", Data("<html>Unavailable</html>".utf8)), "HTML gateway page on a read")
        check(failOver("GET", Data("{".utf8)), "truncated JSON")
        check(!failOver("GET", Data("{}".utf8)), "DTO mismatch does not penalize the host")
        check(!failOver("POST", Data()), "never replay a write after decoding failure")
        let recordFailure = MoviesApiHostHealthTracker.shouldRecordGatewayFailure
        check(!recordFailure("GET", 502, 1), "primary retry still available")
        check(recordFailure("GET", 503, 0), "exhausted gateway retries")
        check(recordFailure("GET", 504, 0), "gateway timeout")
        check(!recordFailure("GET", 500, 0), "endpoint error does not disable a host")
        check(!recordFailure("POST", 502, 0), "write does not affect read routing")

        let loader = PosterMirrorLoader()
        let fast = try? await loader.load(after: .seconds(2)) {
            "primary"
        } mirror: {
            preconditionFailure("fast posters must not trigger another download")
        }
        check(fast == "primary", "fast primary wins")
        let delayed = try? await loader.load(after: .milliseconds(5)) {
            try await Task.sleep(for: .seconds(2))
            return "primary"
        } mirror: { "mirror" }
        check(delayed == "mirror", "a delayed mirror can rescue a stalled poster")
        let unavailable = try? await loader.load(after: .zero) {
            try await Task.sleep(for: .milliseconds(30))
            return "primary"
        } mirror: { nil }
        check(unavailable == "primary", "mirror failure does not interrupt the primary")
        let cancelled = Task {
            try await loader.load(after: .seconds(2)) {
                try await Task.sleep(for: .seconds(2))
                return "primary"
            } mirror: { "mirror" }
        }
        cancelled.cancel()
        let cancelledValue = try? await cancelled.value
        check(cancelledValue == nil, "cancelled cells cannot publish a poster")

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("sloosh_disk_cache_tests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let cache = SlooshDiskCache(namespace: "unit_swr", maxEntries: 12, baseDirectory: tempBase)

        // 1. Fresh write & sync read
        let record = SampleRecord(id: "r1", title: "Интерстеллар", count: 42)
        cache.saveSync(record, key: "movie_1")
        let freshSnap = cache.loadSync(SampleRecord.self, key: "movie_1", freshTTL: 60)
        check(freshSnap?.value == record && freshSnap?.isFresh == true, "Fresh disk snapshot returns exact payload with isFresh == true")

        // 2. Stale-While-Revalidate: expired TTL NEVER deletes cached data on read
        let staleSnap1 = cache.loadSync(SampleRecord.self, key: "movie_1", freshTTL: 0)
        check(staleSnap1?.value == record && staleSnap1?.isFresh == false, "Expired snapshot returns cached value with isFresh == false")
        let staleSnap2 = await cache.load(SampleRecord.self, key: "movie_1", freshTTL: 0)
        check(staleSnap2?.value == record && staleSnap2?.isFresh == false, "Stale snapshot remains intact on disk across subsequent reads")

        // 3. Directory deletion resilience (simulating CacheManager.clearCache())
        try? FileManager.default.removeItem(at: cache.directoryURL)
        check(!FileManager.default.fileExists(atPath: cache.directoryURL.path), "Simulated external cache folder deletion")
        let afterClear = SampleRecord(id: "r2", title: "Начало", count: 7)
        cache.saveSync(afterClear, key: "movie_2")
        let recreatedSnap = cache.loadSync(SampleRecord.self, key: "movie_2", freshTTL: 60)
        check(recreatedSnap?.value == afterClear, "SlooshDiskCache recreates deleted directory transparently on write")

        // 4. Key collision resistance (FNV-1a suffix distinguishes normalized punctuation)
        let nameA = SlooshDiskCache.safeFilename(for: "movie/1:2")
        let nameB = SlooshDiskCache.safeFilename(for: "movie:1/2")
        check(nameA != nameB, "Distinct keys with identical sanitized prefixes map to different files")

        // 5. Corrupt file recovery
        let corruptKey = "corrupt_entry"
        let corruptURL = cache.directoryURL.appendingPathComponent("\(SlooshDiskCache.safeFilename(for: corruptKey)).json")
        try? Data("not-valid-json".utf8).write(to: corruptURL)
        let corruptRead = cache.loadSync(SampleRecord.self, key: corruptKey, freshTTL: 60)
        check(corruptRead == nil && !FileManager.default.fileExists(atPath: corruptURL.path), "Corrupt JSON cache files return nil and self-clean")

        // 6. One-time UserDefaults migration
        let suite = "sloosh.diskcache.migration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyKey = "legacy_payload_v1"
        let legacyPayload = [SampleRecord(id: "m1", title: "Матрица", count: 1)]
        defaults.set(try! JSONEncoder().encode(legacyPayload), forKey: legacyKey)

        let migrated = cache.migrateFromUserDefaultsIfNeeded([SampleRecord].self, key: "migrated_list", defaultsKey: legacyKey, freshTTL: 60, defaults: defaults)
        check(migrated?.value == legacyPayload && migrated?.isFresh == false, "Legacy UserDefaults blob migrates into stale SWR snapshot")
        check(defaults.object(forKey: legacyKey) == nil, "Legacy UserDefaults blob is removed after migration")
        let postMigration = await cache.load([SampleRecord].self, key: "migrated_list", freshTTL: 60)
        check(postMigration?.value == legacyPayload, "Migrated blob persists on disk in Library/Caches")

        // 7. UserFacingError Russian localization & raw-English suppression
        let offlineMsg = UserFacingError.message(for: URLError(.notConnectedToInternet))
        check(offlineMsg.contains("интернет"), "URLError.notConnectedToInternet maps to Russian offline copy")
        let timeoutMsg = UserFacingError.message(for: URLError(.timedOut))
        check(timeoutMsg.contains("время ожидания"), "URLError.timedOut maps to Russian timeout copy")
        let englishError = NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "The operation couldn't be completed."])
        let fallback = "Повторите попытку позже."
        check(UserFacingError.message(for: englishError, fallback: fallback) == fallback, "Raw English NSError descriptions are replaced by Russian fallback")
        let russianError = NSError(domain: "sloosh.tiers", code: 1, userInfo: [NSLocalizedDescriptionKey: "Добавьте хотя бы один фильм."])
        check(UserFacingError.message(for: russianError, fallback: fallback) == "Добавьте хотя бы один фильм.", "Explicit Russian domain errors are preserved intact")

        // 8. MoviesApiHostHealthTracker resilience (no single-blip primary eviction)
        let primary = "https://api.slooshapp.ru"
        let fb1 = "https://api.sloosh.workers.dev"
        let fb2 = "https://api-sloosh.vercel.app"
        let t0 = Date(timeIntervalSince1970: 10_000)
        var health = MoviesApiHostHealthTracker()

        // Single transient failure on primary must NOT evict primary
        health.recordFailure(host: primary, isPrimary: true, at: t0)
        check(health.isHealthy(primary, at: t0), "Single transient URLError must keep primary host healthy")
        check(health.orderedCandidates(primary: primary, fallbacks: [fb1, fb2], at: t0).first == primary, "Primary stays first after 1 transient failure")

        // Success resets consecutive failure streak
        health.recordSuccess(host: primary)
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(5))
        check(health.isHealthy(primary, at: t0.addingTimeInterval(5)), "Success resets primary consecutive failure counter")

        // 2 consecutive failures place primary on short 20s cooldown
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(6))
        // Additional concurrent failures arriving inside the same active cooldown window must NOT escalate 20s -> 40s/60s
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(6.1))
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(6.2))
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(6.3))
        check(!health.isHealthy(primary, at: t0.addingTimeInterval(10)), "Two consecutive failures place primary on cooldown")
        check(health.orderedCandidates(primary: primary, fallbacks: [fb1, fb2], at: t0.addingTimeInterval(10)) == [fb1, fb2], "Fallbacks are tried while primary is on cooldown")

        // Fallback fails fast (1 failure -> 180s cooldown); if all hosts fail, only primary is retried without re-burning blocked mirrors
        health.recordFailure(host: fb1, isPrimary: false, at: t0.addingTimeInterval(11))
        health.recordFailure(host: fb2, isPrimary: false, at: t0.addingTimeInterval(12))
        check(!health.isHealthy(fb1, at: t0.addingTimeInterval(100)), "Blocked fallback stays cooled down for 180s")
        check(health.orderedCandidates(primary: primary, fallbacks: [fb1, fb2], at: t0.addingTimeInterval(15)) == [primary], "When all hosts are cooled down, only primary is retried instead of cooled-down fallbacks")

        // Primary recovers automatically after 20s while blocked fallbacks remain cooled down
        check(health.isHealthy(primary, at: t0.addingTimeInterval(27)), "Primary exits short 20s cooldown automatically")
        check(health.orderedCandidates(primary: primary, fallbacks: [fb1, fb2], at: t0.addingTimeInterval(27)) == [primary], "Only recovered primary is tried while fallbacks remain cooled down")

        // Timeout & persistence guarantees
        check(MoviesApiHostHealthTracker.maxNetworkAttempts(isPrimary: true) == 2, "Primary gets 1 immediate retry")
        check(MoviesApiHostHealthTracker.maxNetworkAttempts(isPrimary: false) == 1, "Fallback mirrors fail fast with 1 attempt")
        check(MoviesApiHostHealthTracker.requestTimeout(isPrimary: false) < MoviesApiHostHealthTracker.requestTimeout(isPrimary: true), "Fallback mirrors use a shorter timeout than primary")
        check(!MoviesApiHostHealthTracker.shouldPersistActiveBase(succeededHost: fb1, currentActiveBase: primary), "Transient fallback success must never overwrite activeBaseURL")
        check(
            MoviesApiHostHealthTracker.shouldFailOverImmediately(for: URLError(.timedOut), hasHealthyFallback: true),
            "Primary timeout with healthy fallback skips redundant second timeout wait"
        )
        check(
            !MoviesApiHostHealthTracker.shouldFailOverImmediately(for: URLError(.networkConnectionLost), hasHealthyFallback: true),
            "Transient keep-alive reset still permits immediate primary retry"
        )
        check(
            !MoviesApiHostHealthTracker.shouldFailOverImmediately(for: URLError(.timedOut), hasHealthyFallback: false),
            "Timeout without healthy fallback keeps primary retry"
        )

        // Repeated unbroken outage steps up cooldown cleanly and resets on recovery
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(28))
        health.recordFailure(host: primary, isPrimary: true, at: t0.addingTimeInterval(29))
        check(health.hasActiveCooldown(for: primary, at: t0.addingTimeInterval(35)), "Repeated failure enters extended cooldown")
        check(health.hasActiveCooldown(for: primary, at: t0.addingTimeInterval(55)), "Second consecutive outage uses stepped 40s cooldown")
        check(health.recordSuccessReportingRecovery(host: primary), "Primary success after cooldown reports recovery")
        check(!health.recordSuccessReportingRecovery(host: primary), "Subsequent healthy success does not re-trigger recovery")

        // Gateway failover URL generation for proxied images
        let primaryImg = URL(string: "https://api.slooshapp.ru/api/v1/images/tmdb/w500/poster.jpg?v=2")!
        let imgFailovers = ImageProxyURLRewriter.failoverImageURLs(
            for: primaryImg,
            orderedGatewayBases: [fb2, primary, fb1]
        )
        check(
            imgFailovers.map(\.absoluteString) == [
                "https://api-sloosh.vercel.app/api/v1/images/tmdb/w500/poster.jpg?v=2",
                "https://api.slooshapp.ru/api/v1/images/tmdb/w500/poster.jpg?v=2",
                "https://api.sloosh.workers.dev/api/v1/images/tmdb/w500/poster.jpg?v=2"
            ],
            "Proxied image fails over to healthy fallback gateways while preserving path and query"
        )
        let brandLogo = URL(string: "https://api.sloosh.workers.dev/api/v1/brand-logos/company/4?appearance=dark&v=3")!
        let brandCandidates = ImageProxyURLRewriter.failoverImageURLs(
            for: brandLogo,
            orderedGatewayBases: ["http://api.slooshapp.ru", "https://untrusted.invalid", primary, fb1],
            knownGatewayHosts: ["api.slooshapp.ru", "api.sloosh.workers.dev"]
        )
        check(brandCandidates.map(\.absoluteString) == [
            "https://api.slooshapp.ru/api/v1/brand-logos/company/4?appearance=dark&v=3",
            brandLogo.absoluteString
        ], "Brand resolver tries trusted HTTPS gateways with its complete appearance/version query")
        for status in [401, 403, 404] {
            check(ImageProxyURLRewriter.shouldTryNextBrandLogoGateway(url: brandLogo, httpStatus: status, hasNextCandidate: true),
                  "A legacy mirror denial does not end a public brand-logo request")
            check(!ImageProxyURLRewriter.shouldTryNextBrandLogoGateway(url: brandLogo, httpStatus: status, hasNextCandidate: false),
                  "A brand lookup stops after its last candidate")
            check(!ImageProxyURLRewriter.shouldTryNextBrandLogoGateway(url: primaryImg, httpStatus: status, hasNextCandidate: true),
                  "Artwork other than typed brand logos keeps its previous HTTP behavior")
        }
        let foreignBrandLogo = URL(string: "https://untrusted.invalid/api/v1/brand-logos/company/4?appearance=light&v=3")!
        check(ImageProxyURLRewriter.failoverImageURLs(
            for: foreignBrandLogo, orderedGatewayBases: [primary], knownGatewayHosts: ["api.slooshapp.ru"]
        ) == [foreignBrandLogo], "Untrusted resolver URL is not rewritten into a private gateway request")
        let malformedBrandLogo = URL(string: "https://api.sloosh.workers.dev/api/v1/brand-logos/invalid/4")!
        check(!ImageProxyURLRewriter.isBrandLogoURL(malformedBrandLogo), "Only typed positive-ID brand routes qualify")
        let extAvatar = URL(string: "https://avatars.mds.yandex.net/get-kinopoisk-image/123/orig")!
        check(
            ImageProxyURLRewriter.failoverImageURLs(for: extAvatar, orderedGatewayBases: [fb2, primary]) == [extAvatar],
            "External non-gateway image URLs are untouched by gateway failover"
        )
        check(
            ImageProxyURLRewriter.originString(for: primaryImg) == "https://api.slooshapp.ru",
            "Canonical origin extractor strips path/query"
        )

        // 9. MoviesApiBootstrapPolicy: workers.dev migration, HTML captive-portal rejection, offline candidate filtering
        check(
            MoviesApiBootstrapPolicy.sanitizeCachedBaseURL(fb1, hasMigratedToPrimary: false) == primary,
            "Unmigrated legacy workers.dev cached base auto-migrates to api.slooshapp.ru"
        )
        check(
            MoviesApiBootstrapPolicy.sanitizeCachedBaseURL(fb1, hasMigratedToPrimary: true) == fb1,
            "Explicit remote config host is respected after one-time primary migration"
        )
        check(
            MoviesApiBootstrapPolicy.sanitizeCachedBaseURL(fb2, hasMigratedToPrimary: true) == primary,
            "Legacy vercel.app cached base is always sanitized to api.slooshapp.ru"
        )
        check(
            MoviesApiBootstrapPolicy.sanitizeCachedBaseURL("https://api.slooshapp.ru/", hasMigratedToPrimary: false) == primary,
            "Trailing slash is stripped from cached base URL"
        )
        check(
            MoviesApiBootstrapPolicy.validatedRemoteConfigJSON(from: Data("<html>Blocked by ISP</html>".utf8)) == nil,
            "HTML captive-portal payload is rejected as invalid endpoint.json"
        )
        check(
            MoviesApiBootstrapPolicy.validatedRemoteConfigJSON(from: Data(#"{"apiBaseUrl":"http://insecure.example"}"#.utf8)) == nil,
            "Non-HTTPS apiBaseUrl is rejected as invalid endpoint.json"
        )
        check(
            MoviesApiBootstrapPolicy.validatedRemoteConfigJSON(from: Data(#"{"apiBaseUrl":"https://api.slooshapp.ru"}"#.utf8)) != nil,
            "Valid HTTPS endpoint.json passes validation"
        )
        let customCandidates = MoviesApiBootstrapPolicy.candidateBaseURLs(
            primary: "https://custom.slooshapp.ru/",
            fallbacks: [fb1, "\(primary)/"],
            defaultBase: "\(primary)/",
            isOffline: false
        )
        check(
            customCandidates == ["https://custom.slooshapp.ru", primary, fb1],
            "Online candidate list prioritizes api.slooshapp.ru ahead of legacy fallbacks and deduplicates trailing slashes"
        )
        check(
            MoviesApiBootstrapPolicy.candidateBaseURLs(primary: primary, fallbacks: [fb1, fb2], defaultBase: primary, isOffline: true) == [primary],
            "Offline requests skip blocked fallback mirrors"
        )

        // 10. ImageProxyURLRewriter: legacy rewriting, w300 logo preservation, Kinopoisk/backdrops Low Data Mode, colorSampleURL
        let workersPoster = URL(string: "https://api.sloosh.workers.dev/api/v1/images/tmdb/w500/abc.jpg")
        let rewrittenWorkers = ImageProxyURLRewriter.rewrite(url: workersPoster, activeImagesBaseURL: primary, isLowQuality: false)
        check(rewrittenWorkers?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w500/abc.jpg", "Legacy workers.dev poster URL rewrites to api.slooshapp.ru")

        let vercelBackdrop = URL(string: "https://api-sloosh.vercel.app/api/v1/images/tmdb/original/bg.jpg")
        let rewrittenVercelHigh = ImageProxyURLRewriter.rewrite(url: vercelBackdrop, activeImagesBaseURL: primary, isLowQuality: false)
        check(rewrittenVercelHigh?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w1280/bg.jpg", "High-quality JPEG backdrop caps at w1280 instead of 4K original")
        let rewrittenVercelLow = ImageProxyURLRewriter.rewrite(url: vercelBackdrop, activeImagesBaseURL: primary, isLowQuality: true)
        check(rewrittenVercelLow?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w780/bg.jpg", "Legacy vercel backdrop URL rewrites to active gateway and respects low quality")

        let originalPngLogo = URL(string: "https://api.slooshapp.ru/api/v1/images/tmdb/original/clearlogo.png")
        check(
            ImageProxyURLRewriter.rewrite(url: originalPngLogo, activeImagesBaseURL: primary, isLowQuality: false)?.absoluteString == originalPngLogo?.absoluteString,
            "PNG ClearLogo stays original in high quality (never rewritten to invalid w1280)"
        )
        check(
            ImageProxyURLRewriter.rewrite(url: originalPngLogo, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w500/clearlogo.png",
            "PNG ClearLogo downsizes safely to w500 in low quality"
        )

        let rawTmdb = URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg")
        let rewrittenTmdb = ImageProxyURLRewriter.rewrite(url: rawTmdb, activeImagesBaseURL: primary, isLowQuality: true)
        check(rewrittenTmdb?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w185/poster.jpg", "Raw TMDB poster proxies through active gateway and downsizes to w185")

        let workersActive = ImageProxyURLRewriter.rewrite(url: workersPoster, activeImagesBaseURL: fb1, isLowQuality: false)
        check(workersActive?.absoluteString == "https://api.sloosh.workers.dev/api/v1/images/tmdb/w500/abc.jpg", "Workers URL is preserved when workers is explicitly the active base")

        let compactLogo = URL(string: "https://api.slooshapp.ru/api/v1/images/tmdb/w300/logo.png")
        check(
            ImageProxyURLRewriter.rewrite(url: compactLogo, activeImagesBaseURL: primary, isLowQuality: false)?.absoluteString == compactLogo?.absoluteString,
            "Explicit w300 catalog logo is preserved in high quality mode"
        )
        check(
            ImageProxyURLRewriter.rewrite(url: compactLogo, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == compactLogo?.absoluteString,
            "Explicit w300 catalog logo is preserved in low quality mode"
        )

        let kpAvatar = URL(string: "https://avatars.mds.yandex.net/get-kinopoisk-image/12345/orig?v=1")
        check(
            ImageProxyURLRewriter.rewrite(url: kpAvatar, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://avatars.mds.yandex.net/get-kinopoisk-image/12345/300x450?v=1",
            "Kinopoisk/Yandex avatar downsizes to 300x450 in low quality while keeping query string"
        )
        let kpBackdrop = URL(string: "https://api.slooshapp.ru/api/v1/images/backdrops/999/original")
        check(
            ImageProxyURLRewriter.rewrite(url: kpBackdrop, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/backdrops/999/small",
            "Backend backdrop proxy downsizes /original to /small in low quality"
        )
        let kpPoster = URL(string: "https://api.slooshapp.ru/api/v1/images/kp/999")
        check(
            ImageProxyURLRewriter.rewrite(url: kpPoster, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/kp_small/999",
            "Backend kp proxy switches /kp/ to /kp_small/ in low quality"
        )
        check(
            ImageProxyURLRewriter.colorSampleURL(from: vercelBackdrop, activeImagesBaseURL: primary)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/tmdb/w300/bg.jpg",
            "colorSampleURL maps 4K TMDB backdrop to compact w300 thumbnail"
        )

        // YouTube trailer thumbnail proxying (img.youtube.com & i.ytimg.com -> active gateway /api/v1/images/yt/...)
        let ytImgThumb = URL(string: "https://img.youtube.com/vi/Way9Dexny3w/hqdefault.jpg")
        check(
            ImageProxyURLRewriter.rewrite(url: ytImgThumb, activeImagesBaseURL: primary, isLowQuality: false)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/yt/Way9Dexny3w/hqdefault.jpg",
            "img.youtube.com trailer thumbnail proxies through active gateway"
        )
        check(
            ImageProxyURLRewriter.rewrite(url: ytImgThumb, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/yt/Way9Dexny3w/mqdefault.jpg",
            "YouTube trailer thumbnail downsizes to mqdefault.jpg in low quality mode"
        )
        let iYtImgThumb = URL(string: "https://i.ytimg.com/vi/uJMCNJP2ipI/maxresdefault.jpg?sqp=123")
        check(
            ImageProxyURLRewriter.rewrite(url: iYtImgThumb, activeImagesBaseURL: primary, isLowQuality: false)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/yt/uJMCNJP2ipI/maxresdefault.jpg",
            "i.ytimg.com trailer thumbnail strips query noise and proxies through active gateway"
        )
        let proxiedYtThumb = URL(string: "https://api.sloosh.workers.dev/api/v1/images/yt/Way9Dexny3w/hqdefault.jpg")
        check(
            ImageProxyURLRewriter.rewrite(url: proxiedYtThumb, activeImagesBaseURL: primary, isLowQuality: true)?.absoluteString == "https://api.slooshapp.ru/api/v1/images/yt/Way9Dexny3w/mqdefault.jpg",
            "Legacy workers.dev proxied YouTube thumbnail rewrites to active gateway and adapts quality"
        )

        // 11. AuthTokenExpiryPolicy: cold-start JWT exp decoding skips unnecessary Google refresh
        func makeJWT(exp: TimeInterval) -> String {
            func b64url(_ text: String) -> String {
                Data(text.utf8).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
            }
            return "\(b64url(#"{"alg":"RS256"}"#)).\(b64url(#"{"exp":\#(Int(exp))}"#)).sig"
        }
        let freshJwt = makeJWT(exp: t0.addingTimeInterval(30 * 60).timeIntervalSince1970)
        check(
            !AuthTokenExpiryPolicy.needsRefresh(idToken: freshJwt, lastRefreshedAt: .distantPast, cooldown: 3000, now: t0),
            "Cold start skips blocking Google refresh when cached JWT still has >5 min remaining"
        )
        let expiringJwt = makeJWT(exp: t0.addingTimeInterval(120).timeIntervalSince1970)
        check(
            AuthTokenExpiryPolicy.needsRefresh(idToken: expiringJwt, lastRefreshedAt: t0, cooldown: 3000, now: t0),
            "JWT expiring within 5-minute leeway triggers proactive refresh"
        )
        check(
            !AuthTokenExpiryPolicy.needsRefresh(idToken: "opaque-token", lastRefreshedAt: t0.addingTimeInterval(-60), cooldown: 3000, now: t0),
            "Non-JWT token falls back to lastRefreshedAt cooldown"
        )
        check(
            AuthTokenExpiryPolicy.needsRefresh(idToken: "opaque-token", lastRefreshedAt: .distantPast, cooldown: 3000, now: t0),
            "Non-JWT token with expired cooldown triggers refresh"
        )

        // 12. MoviesRepositoryCacheKeyPolicy: canonical details cache key prevents double-prefix collisions
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "movie_550", type: "movie") == "movie_550", "Already-prefixed movie ID does not double-prefix")
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "550", type: "movie") == "movie_550", "Numeric ID with movie type canonicalizes to movie_550")
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "tv_42", type: "tv") == "tv_42", "Already-prefixed tv ID does not double-prefix")
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "42", type: "tv") == "tv_42", "Numeric ID with tv type canonicalizes to tv_42")
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "kp_12345", type: "movie") == "movie_kp_12345", "KP ID preserves type isolation")
        check(MoviesRepositoryCacheKeyPolicy.detailsKey(id: "movie_550", type: nil) == "movie_550", "Nil type preserves prefixed ID as-is")

        for dark in [false, true] {
            for reduced in [false, true] {
                check(PosterWaveSurface.backdrop.baseOpacity(dark: dark, reduceTransparency: reduced) == 0,
                      "Hero only paints the wave")
            }
            let standard = PosterWaveSurface.standard.baseOpacity(dark: dark, reduceTransparency: false)
            check(standard > 0 && standard < 0.10, "Shared skeleton tint preserves the underlying surface")
            check(PosterWaveSurface.standard.baseOpacity(dark: dark, reduceTransparency: true) > standard,
                  "Reduce Transparency strengthens skeleton silhouettes")
        }

        var launchClock = LaunchWaveClock()
        let activation = Date(timeIntervalSinceReferenceDate: 10)
        check(launchClock.elapsed(at: activation) == 0, "Inactive launch holds the first wave frame")
        launchClock.setRunning(true, at: activation)
        check(launchClock.elapsed(at: activation) == 0, "Activation keeps the same wave position")
        launchClock.setRunning(true, at: activation.addingTimeInterval(0.125))
        launchClock.setRunning(false, at: activation.addingTimeInterval(0.25))
        let resume = activation.addingTimeInterval(1)
        check(launchClock.elapsed(at: resume) == 0.25, "Interruption freezes the wave without resetting it")
        launchClock.setRunning(true, at: resume)
        check(launchClock.elapsed(at: resume.addingTimeInterval(0.125)) == 0.375, "Resume excludes paused time")

        // 13. PosterPlaceholderPolicy & PosterRevealPacerPolicy: smooth reveal & 45fps hitch-free pacing
        check(abs(PosterPlaceholderPolicy.frameIntervalSeconds - (1.0 / 45.0)) < 0.0001, "Poster wave ticks at 45fps for liquid motion without 120Hz scroll churn")
        check(!PosterPlaceholderPolicy.isAnimationPaused(reduceMotion: false, isSceneActive: true, isLowPowerMode: false), "Active foreground scene runs halftone wave")
        check(PosterPlaceholderPolicy.isAnimationPaused(reduceMotion: true, isSceneActive: true, isLowPowerMode: false), "Reduce Motion pauses halftone wave")
        check(PosterPlaceholderPolicy.isAnimationPaused(reduceMotion: false, isSceneActive: false, isLowPowerMode: false), "Inactive scene pauses halftone wave")
        check(PosterPlaceholderPolicy.isAnimationPaused(reduceMotion: false, isSceneActive: true, isLowPowerMode: true), "Low Power Mode pauses halftone wave")
        check(PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: true, reduceMotion: false) == 0.0, "RAM cache hits reveal immediately with 0ms duration")
        check(PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: false, reduceMotion: false) > 0.25, "Async network/disk loads smoothly crossfade")
        check(PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: false, reduceMotion: true) > 0.0 && PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: false, reduceMotion: true) < PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: false, reduceMotion: false), "Reduce Motion shortens async reveal duration")
        check(PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: true, reduceMotion: false) == 0.0, "RAM cache hits skip vignette materialization")
        check(PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: false, reduceMotion: false) >= 0.45, "Async poster cards use rich vignette materialization duration")
        check(PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: false, reduceMotion: true) > 0.0 && PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: false, reduceMotion: true) < PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: false, reduceMotion: false), "Reduce Motion shortens poster materialization")
        check(PosterPlaceholderPolicy.initialRevealScale(wasCachedInMemory: true, reduceMotion: false) == 1.0, "RAM hits skip scale settle")
        check(PosterPlaceholderPolicy.initialRevealScale(wasCachedInMemory: false, reduceMotion: true) == 1.0, "Reduce Motion skips scale settle")
        check(PosterPlaceholderPolicy.initialRevealScale(wasCachedInMemory: false, reduceMotion: false) > 1.0, "Normal async reveal uses subtle optical settle scale")
        let phaseA1 = PosterPlaceholderPolicy.phaseOffset(forSeed: "https://api.slooshapp.ru/poster/1.jpg")
        let phaseA2 = PosterPlaceholderPolicy.phaseOffset(forSeed: "https://api.slooshapp.ru/poster/1.jpg")
        let phaseB = PosterPlaceholderPolicy.phaseOffset(forSeed: "https://api.slooshapp.ru/poster/2.jpg")
        check(phaseA1 == phaseA2, "Phase offset is deterministic for the same poster URL")
        check(phaseA1 != phaseB, "Different posters receive distinct wave phases")
        check(phaseA1 >= 0.0 && phaseA1 < 2.0 * Double.pi, "Phase offset stays within [0, 2pi)")
        check(PosterPlaceholderPolicy.phaseOffset(forSeed: nil) == 0.0, "Nil seed returns zero phase")

        var pacer = PosterRevealPacerPolicy(maxRevealsPerWindow: 2, windowDurationSeconds: 0.018)
        let burstStart = Date(timeIntervalSince1970: 5_000)
        check(pacer.reserveRevealDelay(now: burstStart) == 0.0, "First poster in burst reveals immediately")
        check(pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.002)) == 0.0, "Second poster in same window reveals immediately")
        let thirdDelay = pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.003))
        let fourthDelay = pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.003))
        let fifthDelay = pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.004))
        var maxDelay = fifthDelay
        for i in 0..<20 {
            maxDelay = max(maxDelay, pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.005 + Double(i) * 0.0001)))
        }
        check(thirdDelay > 0.0 && thirdDelay <= 0.020, "Third poster in burst is paced to next frame window")
        check(abs(fourthDelay - thirdDelay) < 0.001, "Fourth poster shares the second frame bucket")
        check(fifthDelay > thirdDelay, "Fifth poster advances to the next frame bucket")
        check(maxDelay <= 0.140001, "Burst pacer caps maximum stagger delay at 140ms")
        check(pacer.reserveRevealDelay(now: burstStart.addingTimeInterval(0.050)) == 0.0, "Pacer resets to 0ms once frame window elapses")

        print("sloosh-cache-and-error: \(checks) checks passed")
    }
}
