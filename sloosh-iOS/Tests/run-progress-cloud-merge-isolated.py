#!/usr/bin/env python3
"""Exercise the actual progress merge method with a temporary Foundation-only context.
SwiftData storage, authentication and cloud transport are test doubles; predicate
expressions run as equivalent Swift closures (Linux lacks SwiftData). No real account, production files or network.
"""
import argparse
import os
import pathlib
import subprocess
import tempfile

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", type=pathlib.Path)
    parser.add_argument("--show-unresolved", action="store_true")
    args = parser.parse_args()
    root = pathlib.Path(__file__).resolve().parents[1]
    src = root / "sloosh" / "Sources" / "Data"
    store = (args.store or src / "Repositories" / "PlaybackProgressStore.swift").read_text()
    schema = (src / "Models" / "Schema.swift").read_text()
    schema = schema.replace("import SwiftData\n", "").replace("@Model\n", "").replace("@Attribute(.unique) ", "")
    schema = schema[schema.index("final class ProgressRecordModel"):]
    models = store[store.index("public struct PlaybackProgressRecord"):store.index("public struct PlaybackMediaMetadata")]
    merge = store[store.index("    public func syncRemoteProgressToLocal("):store.index("    public func syncRemoteMetadataToLocal(")]
    tombstone = store[store.index("    public func isTombstoned("):store.index("    private func", store.index("    public func isTombstoned("))]
    # Replace only the SwiftData predicate macro syntax with equivalent closures. Linux
    # Foundation Predicate traps on plain-model stored-property key paths in this fixture.
    merge = merge.replace("let predicate = #Predicate<ProgressRecordModel>", "let predicate: (ProgressRecordModel) -> Bool = makeTestPredicate").replace("#Predicate", "makeTestPredicate")
    # Expected baseline failures prove runtime checks exercise actual production branches.
    with tempfile.TemporaryDirectory(prefix="sloosh-progress-merge-") as directory:
        test = pathlib.Path(directory) / "harness.swift"
        test.write_text("import Foundation\n" + models + schema + HARNESS + tombstone + merge + TESTS)
        binary = pathlib.Path(directory) / "fixture"
        swiftc = os.environ.get("SWIFTC", "swiftc")
        subprocess.run([swiftc, "-parse-as-library", str(src / "Models" / "AllohaTranslationPolicy.swift"),
                        str(test), "-o", str(binary)], check=True)
        cmd = [str(binary)]
        if args.show_unresolved:
            cmd += ["--show-unresolved"]
        subprocess.run(cmd, check=True)

HARNESS = r"""
struct FetchDescriptor<T> {
    let predicate: (T) -> Bool
}
func makeTestPredicate<T>(_ expression: @escaping (T) -> Bool) -> (T) -> Bool { expression }
final class TestContext {
    var objects: [AnyObject] = []
    func fetch<T>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        objects.compactMap { $0 as? T }.filter(descriptor.predicate)
    }
    func insert(_ object: AnyObject) { objects.append(object) }
    func delete(_ object: AnyObject) { objects.removeAll { $0 === object } }
    func save() throws {}
}
struct TestUser {
    var id = "u"
    var idToken = "synthetic-only"
}
@MainActor final class AuthRepository {
    static let shared = AuthRepository()
    var currentUser: TestUser? = TestUser()
}
@MainActor final class CloudSyncService {
    static let shared = CloudSyncService()
    var lastSyncDate: Date? = Date()
    func pushRemoteProgress(_ records: [PlaybackProgressRecord], userId: String, idToken: String?) async {}
}
@MainActor final class Harness {
    let context = TestContext()
    var tombstones: [String: TimeInterval] = [:]
    var currentUserId: String { AuthRepository.shared.currentUser?.id ?? "guest" }
    var recordModelCache: [String: ProgressRecordModel] = [:]
    var isRecordCacheLoaded = false
    var isLastPlayedCacheLoaded = false
    var isLastVoiceoverCacheLoaded = false
    func ensureRecordCacheLoaded() {}
    func ensureLastPlayedCacheLoaded() {}
    func ensureLastVoiceoverCacheLoaded() {}
    func loadTombstones() -> [String: TimeInterval] { tombstones }
    func listProgressRecords() -> [PlaybackProgressRecord] { [] }
}
"""
# Merge and tombstone methods belong in the harness class; close it in TESTS rather than HARNESS.
HARNESS = HARNESS.rsplit("}", 1)[0]
TESTS = r"""
}
@main @MainActor struct Regression {
    static var passes = 0
    static var failures = 0
    static func check(_ condition: @autoclosure () -> Bool, _ why: String) {
        if condition() { passes += 1; print("PASS:", why) }
        else { failures += 1; print("FAIL:", why) }
    }
    static let now = Int(Date().timeIntervalSince1970 * 1000)
    static func row(_ n: Int, _ age: Int, _ voice: String, _ id: Int = 1) -> PlaybackProgressRecord {
        PlaybackProgressRecord(mediaId: "kp_\(id)_s1_e\(n)", kpId: id, season: 1, episode: n,
            voiceover: voice, positionSec: 30, durationSec: 300, updatedAtMs: now - age)
    }
    static func local(_ h: Harness, _ r: PlaybackProgressRecord, user: String = "u") {
        h.context.insert(ProgressRecordModel(userId: user, mediaId: r.mediaId, kpId: r.kpId,
            season: r.season, episode: r.episode, voiceover: r.voiceover, positionSec: r.positionSec,
            durationSec: r.durationSec, updatedAtMs: r.updatedAtMs))
    }
    static func hint(_ h: Harness, _ ep: Int, _ dub: String, user: String = "u", id: Int = 1) {
        h.context.insert(LastPlayedEpisodeModel(userId: user, kpId: id, season: 1, episode: ep))
        h.context.insert(LastPlayedVoiceoverModel(userId: user, key: "alloha.lastVoiceover.kp_\(id)", source: "alloha", voiceover: dub))
        h.context.insert(LastPlayedVoiceoverModel(userId: user, key: "preferred.lastVoiceover.kp_\(id)", source: "preferred", voiceover: dub))
    }
    static func selected(_ h: Harness, user: String = "u", id: Int = 1) -> Int? {
        h.context.objects.compactMap { $0 as? LastPlayedEpisodeModel }
            .first { $0.userId == user && $0.kpId == id }?.episode
    }
    static func voice(_ h: Harness, user: String = "u", id: Int = 1, source: String = "alloha") -> String? {
        h.context.objects.compactMap { $0 as? LastPlayedVoiceoverModel }
            .first { $0.userId == user && $0.key == "\(source).lastVoiceover.kp_\(id)" }?.voiceover
    }
    static func main() async {
        let olderRows = [row(1, 200, "Old1"), row(2, 200, "Old2"), row(3, 200, "Old3")]
        let permutations = [[0,1,2], [0,2,1], [1,0,2], [1,2,0], [2,0,1], [2,1,0]]
        for order in permutations {
            let h = Harness()
            for n in 1...3 { local(h, row(n, 100, "Local")) }
            hint(h, 6, "Manually chosen")
            await h.syncRemoteProgressToLocal(order.map { olderRows[$0] }, userId: "u")
            check(selected(h) == 6 && voice(h) == "Manually chosen", "Older losers leave manual episode/dub untouched, permutation \(order)")
            check(h.context.objects.compactMap { $0 as? ProgressRecordModel }.allSatisfy { $0.voiceover == "Local" }, "Newer progress remains untouched, permutation \(order)")
        }
        let existing = Harness()
        local(existing, row(1, 200, "A"))
        hint(existing, 1, "A")
        await existing.syncRemoteProgressToLocal([row(2, 50, "B")], userId: "u")
        check(selected(existing) == 2 && voice(existing) == "B" && voice(existing, source: "preferred") == "A", "Same-account newer playback on another device still restores latest accepted row (existing preferred unchanged)")
        let cold = Harness()
        await cold.syncRemoteProgressToLocal([row(4, 10, "ColdDub")], userId: "u")
        check(selected(cold) == 4 && voice(cold) == "ColdDub" && voice(cold, source: "preferred") == "ColdDub", "Cold-login single-row behavior unchanged")
        let foreign = Harness()
        hint(foreign, 5, "Other account", user: "other")
        await foreign.syncRemoteProgressToLocal([row(1, 1, "Wrong account")], userId: "other")
        check(selected(foreign, user: "other") == 5 && voice(foreign, user: "other") == "Other account", "In-flight previous-account sync is rejected")
        let deleted = Harness()
        local(deleted, row(1, 10, "Deleted"))
        deleted.tombstones["kp_1"] = Date().timeIntervalSince1970
        await deleted.syncRemoteProgressToLocal([row(1, 1, "Deleted")], userId: "u")
        check(selected(deleted) == nil && voice(deleted) == nil && deleted.context.objects.isEmpty, "Tombstoned episode does not recreate progress or hints")
        let independent = Harness()
        hint(independent, 99, "Other root", id: 2)
        hint(independent, 77, "Other user", user: "other")
        hint(independent, 2, "Local")
        local(independent, row(1, 10, "Local"))
        await independent.syncRemoteProgressToLocal([row(1, 20, "Older")], userId: "u")
        check(selected(independent, id: 2) == 99 && voice(independent, id: 2) == "Other root", "Other title unaffected")
        check(selected(independent, user: "other") == 77 && voice(independent, user: "other") == "Other user", "Other account unaffected")
        if CommandLine.arguments.contains("--show-unresolved") {
            // These deliberately do not gate the narrow patch: they demonstrate why
            // broader manual-vs-cloud policy cannot be claimed fixed or changed invisibly.
            var results = Set<Int>()
            for order in permutations {
                let h = Harness()
                await h.syncRemoteProgressToLocal(order.map { [row(1, 200, "A"), row(2, 10, "B"), row(3, 100, "C")][$0] }, userId: "u")
                if let ep = selected(h) { results.insert(ep) }
            }
            print("UNRESOLVED: cold multiple-row results across permutations:", results.sorted())
            let h = Harness()
            hint(h, 5, "Ambiguous hint")
            local(h, row(1, 100, "Local"))
            await h.syncRemoteProgressToLocal([row(3, 10, "Newer cloud")], userId: "u")
            print("UNRESOLVED: manually selected or historical auto-hint overwritten by newer different episode:", selected(h) as Any)
        }
        print("PASS count: \(passes); FAIL count: \(failures)")
        if failures > 0 { exit(1) }
    }
}
"""

if __name__ == "__main__":
    main()
