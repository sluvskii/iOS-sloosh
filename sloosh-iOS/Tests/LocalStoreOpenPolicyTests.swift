import Foundation
#if canImport(SwiftData)
import SwiftData
@available(macOS 14, iOS 17, *)
@Model final class FixtureFavorite {
    var title: String
    init(title: String) { self.title = title }
}
#endif

@main
struct LocalStoreOpenPolicyTests {
    enum Failure: Error { case protectedData, unavailableMemory }

    @MainActor static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) } // private test fixture only
        let expected = ["default.store": Data([1, 23]), "default.store-wal": Data([2, 34]),
                        "default.store-shm": Data([3, 45]), "user-export.bak": Data([4, 56]),
                        "default.store.corrupted.0.bak": Data([5, 67])]
        for (name, bytes) in expected { try bytes.write(to: directory.appendingPathComponent(name)) }
        func intact() throws {
            let names = try fm.contentsOfDirectory(atPath: directory.path)
            precondition(Set(names) == Set(expected.keys))
            for (name, bytes) in expected {
                let actual = try Data(contentsOf: directory.appendingPathComponent(name))
                precondition(actual == bytes)
            }
        }
        let store = directory.appendingPathComponent("default.store")
        for failures in 0...2 {
            var attempts = 0, notices = 0, fallback = 0
            let opened = try LocalStoreOpenPolicy.open(persistent: {
                attempts += 1
                if attempts <= failures { throw Failure.protectedData }
                return try Data(contentsOf: store)
            }, recoveryOnly: {
                fallback += 1
                return Data()
            }, onFailure: { _ in notices += 1 })
            precondition(attempts == min(failures + 1, 2) && notices == failures)
            precondition(opened.isPersistent == (failures < 2) && fallback == (failures == 2 ? 1 : 0))
            precondition(opened.value == (failures < 2 ? expected["default.store"]! : Data()))
            try intact()
        }
        do {
            let _: LocalStoreOpenPolicy.Opened<Data> = try LocalStoreOpenPolicy.open(
                persistent: { throw Failure.protectedData }, recoveryOnly: { throw Failure.unavailableMemory }, onFailure: { _ in })
            preconditionFailure("fallback failure must not look like a healthy empty store")
        } catch Failure.unavailableMemory {
            try intact()
        }
        #if canImport(SwiftData)
        if #available(macOS 14, iOS 17, *) {
            // Real ModelContainer round-trip: seed on disk, inject two failed opens, then
            // simulate the next launch with the same disk configuration. No user store is touched.
            let schema = Schema([FixtureFavorite.self])
            let config = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("fixture.store"))
            do {
                let initial = try ModelContainer(for: schema, configurations: [config])
                initial.mainContext.insert(FixtureFavorite(title: "saved offline"))
                try initial.mainContext.save()
            }
            let unavailable = try LocalStoreOpenPolicy.open(persistent: { () throws -> ModelContainer in
                throw Failure.protectedData
            }, recoveryOnly: {
                try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
            }, onFailure: { _ in })
            precondition(!unavailable.isPersistent)
            let nextLaunch = try LocalStoreOpenPolicy.open(persistent: {
                try ModelContainer(for: schema, configurations: [config])
            }, recoveryOnly: { throw Failure.unavailableMemory }, onFailure: { _ in })
            let rows = try nextLaunch.value.mainContext.fetch(FetchDescriptor<FixtureFavorite>())
            precondition(nextLaunch.isPersistent && rows.map(\.title) == ["saved offline"])
            print("PASS: real SwiftData favorite survives a failed-open session and relaunch")
        }
        #endif
        print("PASS: cold open, successful in-place retry, protected-store failure, failed recovery; store/WAL/SHM and unrelated backups unchanged")
    }
}
