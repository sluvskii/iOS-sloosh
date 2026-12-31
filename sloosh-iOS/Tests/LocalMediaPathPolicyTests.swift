import Foundation

@main
struct LocalMediaPathPolicyTests {
    static func main() {
        var count = 0
        func check(_ condition: Bool, _ description: String) {
            precondition(condition, description)
            count += 1
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let docs = root.appendingPathComponent("Documents")
        let downloads = docs.appendingPathComponent("downloads")
        do {
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("Setup failed: cannot create downloads directory: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: root) }

        // Allowed: everything under the downloads directory.
        for path in ["downloads/movies/1/local.m3u8", "downloads/shows/1/s1_e1/segment.ts",
                     "downloads/movies/1/../1/key.bin", "downloads/a/./b/file.ts"] {
            check(LocalMediaPathPolicy.resolve(path, documents: docs) != nil, "must resolve inside downloads: \(path)")
        }
        // Traversal attempts, including via folders that do not exist on disk.
        for path in ["../Library/Preferences/com.sloosh.ios.plist", "downloads/../../Library/secret",
                     "downloads/../profile.json", "profile.json", "downloads-other/file", "downloads",
                     "downloads/missing/../../../Library/secret"] {
            check(LocalMediaPathPolicy.resolve(path, documents: docs) == nil, "must reject: \(path)")
        }
        // Traversal through a folder that exists but is still inside downloads stays inside.
        let sub = downloads.appendingPathComponent("movies", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("Setup failed: cannot create downloads/movies: \(error)")
        }
        check(LocalMediaPathPolicy.resolve("downloads/movies/../../downloads/x.ts", documents: docs) != nil,
              "internal traversal staying inside downloads is allowed")

        // A prior completed public download with a standalone file retains its
        // exact file path. Do not copy, rename or delete files during selection.
        let legacy = downloads.appendingPathComponent("movies/legacy")
        let foreign = downloads.appendingPathComponent("movies/other")
        do {
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
            let ts = legacy.appendingPathComponent("video.ts")
            let named = legacy.appendingPathComponent("old-video.mp4")
            let other = foreign.appendingPathComponent("movie.mp4")
            let bytes = Data([7, 8, 9])
            try bytes.write(to: ts)
            try bytes.write(to: named)
            try bytes.write(to: other)
            let choose: (String) -> [URL] = { name in
                LocalMediaPathPolicy.legacyStandaloneFiles(directory: "downloads/movies/legacy", preferredName: name, documents: docs)
            }
            check(choose("old-video.mp4").map(\.lastPathComponent) == ["old-video.mp4", "video.ts"],
                  "Legacy named MP4 then TS fallback retained")
            check(choose("local.m3u8").map(\.lastPathComponent) == ["video.ts"],
                  "Legacy TS still found when stored metadata names an old playlist")
            check(choose("../other/movie.mp4").map(\.lastPathComponent) == ["video.ts"],
                  "Legacy fallback cannot read another item's named file")
            try FileManager.default.createSymbolicLink(at: legacy.appendingPathComponent("link.mp4"), withDestinationURL: other)
            check(choose("link.mp4").map(\.lastPathComponent) == ["video.ts"],
                  "Legacy named symlink crossing item boundary rejected")
            check(choose("old-video.mp4").allSatisfy { (try? Data(contentsOf: $0)) == bytes },
                  "File selection preserved existing content")
            try Data().write(to: ts)
            check(choose("local.m3u8").isEmpty, "Zero-byte TS is not a candidate")
        } catch {
            preconditionFailure("Legacy file fixture failed: \(error)")
        }

        // A symlink pointing outside the downloads boundary must not resolve.
        // Only asserted when the link itself was actually created and its
        // target directory exists; on some runners Foundation refuses to
        // expand links whose final component is missing, which is a testing
        // environment quirk, not a policy property.
        let outside = root.appendingPathComponent("Library")
        do {
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let link = downloads.appendingPathComponent("escape", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            _ = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            let linkedSecret = link.appendingPathComponent("secret.txt")
            try? "x".write(to: linkedSecret, atomically: true, encoding: .utf8)
            check(LocalMediaPathPolicy.resolve("downloads/escape/secret.txt", documents: docs) == nil,
                  "symlink escape must be rejected")
        } catch {
            // Setup for the symlink case failed (sandbox restrictions etc.):
            // skip it rather than fail on environment quirks.
        }

        print("Local media path policy: \(count) checks passed")
    }
}
