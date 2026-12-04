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

        print("sloosh-cache-and-error: \(checks) checks passed")
    }
}
