import Foundation
import AVFoundation
import CoreMedia
import CommonCrypto

@main
struct OfflineDownloadsTests {
    static var passed = 0
    static var failed = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL: \(message)\n", stderr)
        }
    }

    static func step(_ message: String) {
        print("-> \(message)")
        fflush(stdout)
    }

    static func main() async {
        step("1/5 Testing HLS master and media playlist parsing")
        testMasterAndMediaParsing()
        step("2/5 Testing MPEG-TS muxed and split-audio AES-128 remuxing")
        await testMpegTSMuxedAndSplitRemux()
        step("3/5 Testing fMP4 split remuxing and legacy broken video.mp4 repair")
        await testFmp4SplitAndLegacyRepair()
        step("4/5 Testing DownloadsView UI contracts")
        testDownloadsViewUiContracts()
        step("5/5 Testing CDN failover, manifest compatibility, and silent-audio recovery remux")
        await testFailoverCompatibilityAndSilentAudioRecovery()

        testLocalPackageCompletion()

        if failed > 0 {
            fputs("\nOfflineDownloadsTests: \(passed) passed, \(failed) FAILED\n", stderr)
            exit(1)
        }
        print("OfflineDownloadsTests: all \(passed) checks passed")
    }

    static func testLocalPackageCompletion() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sloosh-completion-" + UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        func url(_ s: String) -> URL { dir.appendingPathComponent(s) }
        func write(_ s: String, _ d: Data) throws { try d.write(to: url(s), options: .atomic) }
        let manifest = DownloadManifest(itemId: "test", segmentUrls: [
            URL(fileURLWithPath: "/synthetic/0"), URL(fileURLWithPath: "/synthetic/1")
        ], headers: [:], keyUrl: nil, localDirectory: "test")
        func accepts(_ m: DownloadManifest?) -> Bool {
            do { try OfflineHLSPackage.validate(directory: dir, manifest: m); return true }
            catch { return false }
        }
        let full = "#EXTM3U\n#EXTINF:4,\nsegment_0.ts\n#EXTINF:4,\nsegment_1.ts\n#EXT-X-ENDLIST"
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try write("local.m3u8", Data(full.utf8))
            try write("segment_0.ts", Data([1]))
            check(!accepts(manifest), "One missing segment prevents completion on remux fallback")
            try write("segment_1.ts", Data())
            check(!accepts(manifest), "A zero-byte expected segment prevents completion")
            try write("temp", Data([2, 3]))
            try OfflineHLSPackage.commitSegment(from: url("temp"), to: url("segment_1.ts"), expectedSize: 2)
            check(accepts(manifest), "Completes only after the final segment commits")
            let publicLegacyJson = """
            {
                "itemId": "test",
                "segmentUrls": ["https://fixture.invalid/0.ts", "https://fixture.invalid/1.ts"],
                "headers": {"Referer":"https://fixture.invalid/"},
                "keyUrl": null,
                "localDirectory": "downloads/movies/1"
            }
            """
            let decodedLegacy = try JSONDecoder().decode(DownloadManifest.self, from: Data(publicLegacyJson.utf8))
            check(decodedLegacy.entries.map(\.fileName) == ["segment_0.ts", "segment_1.ts"],
                  "Old public manifest retains exact on-disk segment names")
            check(decodedLegacy.entries.allSatisfy { $0.duration == 0 && $0.trackKind == "muxed" },
                  "Legacy zero-duration entries remain compatible with stored media")
            check(accepts(decodedLegacy), "Completed package from old public version remains valid")
            let alreadySavedFirst = try Data(contentsOf: url("segment_0.ts"))
            try fm.removeItem(at: url("segment_1.ts"))
            check(!accepts(decodedLegacy), "Partial old public package remains incomplete until resumed")
            try write("legacy-resume-tmp", Data([2, 3]))
            try OfflineHLSPackage.commitSegment(from: url("legacy-resume-tmp"), to: url("segment_1.ts"), expectedSize: 2)
            check(accepts(decodedLegacy) &&
                  (try? Data(contentsOf: url("segment_0.ts"))) == alreadySavedFirst,
                  "Resumed old package passes without changing previous downloaded bytes")
            do {
                try OfflineHLSPackage.commitSegment(from: url("absent-temp"), to: url("segment_1.ts"), expectedSize: 2)
                check(false, "Missing temporary file must fail without replacing valid bytes")
            } catch {
                check((try? Data(contentsOf: url("segment_1.ts"))) == Data([2, 3]), "Failed commit keeps previously good segment")
            }
            try write("blocked", Data([7]))
            try write("temp2", Data([9]))
            do {
                try OfflineHLSPackage.commitSegment(from: url("temp2"), to: url("blocked").appendingPathComponent("seg"), expectedSize: 1)
                check(false, "Unwritable destination must not complete")
            } catch { check(true, "Disk failure returned to caller; index must not advance") }
            try write("local.m3u8", Data("#EXTM3U\nsegment_0.ts\n".utf8))
            check(!accepts(manifest), "Playlist shortened after download cannot satisfy manifest")
            try write("local.m3u8", Data("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI=\"audio.m3u8\"\nvideo.m3u8".utf8))
            try write("video.m3u8", Data("#EXTM3U\nsegment_0.ts".utf8))
            check(!accepts(nil), "Even without a manifest, missing split-audio playlist is incomplete")
            try write("audio.m3u8", Data("#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\nsegment_1.ts".utf8))
            check(!accepts(manifest), "Missing init map prevents success")
            try write("init.mp4", Data([4]))
            check(accepts(manifest), "Both tracks and init are locally available")
            try write("audio.m3u8", Data("#EXTM3U\nlocal.m3u8".utf8))
            check(!accepts(nil), "Cyclic local playlists cannot be counted as ready")
            // Run real parser output, with split tracks, encryption key, init
            // maps and byte ranges (no network, no cryptographic material).
            let videoSource = """
            #EXTM3U
            #EXT-X-VERSION:6
            #EXT-X-MEDIA-SEQUENCE:0
            #EXT-X-KEY:METHOD=AES-128,URI="fixture.key"
            #EXT-X-MAP:URI="fixture-init.mp4"
            #EXTINF:4.0,
            #EXT-X-BYTERANGE:4@0
            fixture-video.mp4
            #EXT-X-ENDLIST
            """
            let audioSource = """
            #EXTM3U
            #EXT-X-VERSION:6
            #EXT-X-MAP:URI="fixture-audio-init.mp4"
            #EXTINF:4.0,
            fixture-audio.mp4
            #EXT-X-ENDLIST
            """
            let base = URL(string: "https://example.invalid/fixture.m3u8")!
            let video = HlsDownloadPlaylistParser.parseMediaPlaylist(content: videoSource, baseUrl: base, trackKind: "video", filePrefix: "v_")
            let audio = HlsDownloadPlaylistParser.parseMediaPlaylist(content: audioSource, baseUrl: base, trackKind: "audio", filePrefix: "a_")
            let entries = video.segments + audio.segments
            let split = DownloadManifest(itemId: "test-split", segmentUrls: entries.map(\.url), headers: [:],
                keyUrl: nil, localDirectory: "test", entries: entries, isSplitAudio: true, isFmp4: true)
            try write("local.m3u8", Data(HlsDownloadPlaylistParser.buildLocalMasterPlaylist(videoPlaylistName: "video.m3u8", audioPlaylistName: "audio.m3u8", audioName: "Test", bandwidth: 1_000_000).utf8))
            try write("video.m3u8", Data(video.rewrittenPlaylist.utf8))
            try write("audio.m3u8", Data(audio.rewrittenPlaylist.utf8))
            for map in video.initMaps + audio.initMaps { try write(map.fileName, Data([1])) }
            for seg in entries { try write(seg.fileName, Data(repeating: 1, count: Int(seg.byteRangeLength ?? 4))) }
            guard entries.count == 2, let key = video.keys.first, let videoSegment = video.segments.first else {
                check(false, "Split fixture parser must produce two segments and a key")
                return
            }
            check(!accepts(split), "Parser-generated HLS with an absent key cannot be completed")
            try write(key.fileName, Data(repeating: 0, count: 15))
            check(!accepts(split), "Wrong-sized AES-128 key cannot be completed")
            try write(key.fileName, Data(repeating: 0, count: 16))
            check(accepts(split), "Complete parser-generated encrypted split-audio package accepted")
            try write(videoSegment.fileName, Data([1, 2, 3]))
            check(!accepts(split), "File shorter than expected byte-range length is incomplete")
        } catch { check(false, "Offline package fixture failed unexpectedly: \(error)") }
    }

    // MARK: - 1. HLS Playlist Parser Tests

    static func testMasterAndMediaParsing() {
        let splitMaster = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="ru",URI="https://cdn.example.com/v/a0.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus1",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="ru",URI="https://cdn.example.com/v/a1.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="eng2",DEFAULT=NO,AUTOSELECT=NO,LANGUAGE="en",URI="https://cdn.example.com/v/a2.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover-audio0",NAME="rus0",DEFAULT=YES,URI="https://bad.example.com/v/a0.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=3840x2160,CODECS="av01.0.08M.08",AUDIO="audio0"
        https://cdn.example.com/v/4k_av1.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080,CODECS="avc1.640028",AUDIO="audio0"
        https://cdn.example.com/v/1080.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720,CODECS="avc1.64001f",AUDIO="audio0"
        https://cdn.example.com/v/720.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720,AUDIO="failover-audio0"
        https://bad.example.com/v/720.m3u8
        """

        let sel720 = HlsDownloadPlaylistParser.resolveMasterPlaylist(
            content: splitMaster,
            baseUrl: URL(string: "https://cdn.example.com/v/master.m3u8")!,
            targetHeight: 720,
            preferredVoiceName: "LostFilm",
            availableVoices: ["Дубляж", "LostFilm", "Original"]
        )
        check(sel720.videoPlaylistUrl.absoluteString == "https://cdn.example.com/v/720.m3u8", "Master selects exact 720p H.264 variant")
        check(sel720.audioPlaylistUrl?.absoluteString == "https://cdn.example.com/v/a1.m3u8", "Master maps LostFilm ordinal to audio track a1.m3u8")
        check(sel720.audioDisplayName == "LostFilm", "Master resolves localized voice display name")

        let sel1080 = HlsDownloadPlaylistParser.resolveMasterPlaylist(
            content: splitMaster,
            baseUrl: URL(string: "https://cdn.example.com/v/master.m3u8")!,
            targetHeight: 1080,
            preferredVoiceName: nil,
            availableVoices: ["Дубляж", "LostFilm", "Original"]
        )
        check(sel1080.videoPlaylistUrl.absoluteString == "https://cdn.example.com/v/1080.m3u8", "Master selects 1080p ignoring 4K AV1 & failover")
        check(sel1080.selectedBandwidth == 3200000, "Master extracts BANDWIDTH immediately after colon")
        check(sel1080.audioPlaylistUrl?.absoluteString == "https://cdn.example.com/v/a0.m3u8", "Master falls back to DEFAULT=YES audio track")

        // Complex fMP4 media playlist with #EXT-X-MAP + BYTERANGE + rotating #EXT-X-KEY + MEDIA-SEQUENCE + ad discontinuity
        let fmp4Playlist = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example.com/k1.bin",IV=0x000102030405060708090a0b0c0d0e0f
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:1024@720
        chunk_1.m4s
        #EXT-X-DISCONTINUITY
        #EXTINF:5.0,
        https://evil-ad.example.com/ads/promo.m4s
        #EXT-X-DISCONTINUITY
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:6.0,
        chunk_2.m4s
        #EXT-X-ENDLIST
        """
        let parsedMedia = HlsDownloadPlaylistParser.parseMediaPlaylist(
            content: fmp4Playlist,
            baseUrl: URL(string: "https://cdn.example.com/v/1080.m3u8")!,
            trackKind: "video",
            filePrefix: "v_",
            isCollaps: false
        )
        check(parsedMedia.isFmp4 == true, "Detects fMP4 playlist via EXT-X-MAP / .m4s")
        check(parsedMedia.initMaps.count == 1 && parsedMedia.initMaps.first?.fileName == "v_init_0.mp4", "Extracts fMP4 init map download")
        check(parsedMedia.initMaps.first?.byteRangeStart == 0 && parsedMedia.initMaps.first?.byteRangeLength == 720, "Preserves init BYTERANGE")
        check(parsedMedia.keys.count == 1 && parsedMedia.keys.first?.fileName == "v_key_0.bin", "Extracts unique AES-128 key URL")
        check(parsedMedia.segments.count == 2, "Filters ad discontinuity segment keeping 2 media segments")
        check(parsedMedia.segments.first?.byteRangeStart == 720 && parsedMedia.segments.first?.byteRangeLength == 1024, "Preserves segment BYTERANGE")
        check(parsedMedia.segments.first?.keyFileName == "v_key_0.bin" && parsedMedia.segments.dropFirst().first?.keyFileName == nil, "Respects METHOD=NONE on second segment")
        check(!parsedMedia.rewrittenPlaylist.contains("#EXT-X-BYTERANGE"), "Rewritten local playlist omits remote BYTERANGE tags")
        check(parsedMedia.rewrittenPlaylist.contains("#EXT-X-MAP:URI=\"v_init_0.mp4\""), "Rewritten local playlist references local init file")
    }

    // MARK: - 2. Real Binary MPEG-TS (Muxed & Split + AES-128) -> Standard MP4 Tests

    static func testMpegTSMuxedAndSplitRemux() async {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("sloosh_ts_test_\(UUID().uuidString)")
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let keyData = Data([0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, 0x01])
        guard let vTs1 = HlsSegmentShield.buildBlackReplacementTs(width: 640, height: 360, ptsStart90k: 90_000, durationSeconds: 2.0),
              let vTs2 = HlsSegmentShield.buildBlackReplacementTs(width: 640, height: 360, ptsStart90k: 270_000, durationSeconds: 2.0) else {
            check(false, "Failed to synthesize H.264 test MPEG-TS")
            return
        }
        let aTs1 = HlsSegmentShield.buildSilentAudioReplacementTs(sampleRateIndex: 3, channelConfig: 2, ptsStart90k: 90_000, durationSeconds: 2.0)
        let aTs2 = HlsSegmentShield.buildSilentAudioReplacementTs(sampleRateIndex: 3, channelConfig: 2, ptsStart90k: 270_000, durationSeconds: 2.0)

        let v1Url = workDir.appendingPathComponent("v_seg_0.ts")
        let v2Url = workDir.appendingPathComponent("v_seg_1.ts")
        let a1Url = workDir.appendingPathComponent("a_seg_0.ts")
        let a2Url = workDir.appendingPathComponent("a_seg_1.ts")
        let outUrl = workDir.appendingPathComponent("split_output.mp4")

        do {
            try vTs1.write(to: v1Url)
            // Encrypt vTs2 with AES-128-CBC (sequence = 5) to verify decryption + continuity
            let encryptedV2 = encryptAES128(data: vTs2, key: keyData, sequence: 5)!
            try encryptedV2.write(to: v2Url)
            try aTs1.write(to: a1Url)
            try aTs2.write(to: a2Url)

            check(OfflineMediaRemuxer.inspectContainer(at: v1Url) == .mpegTS, "Detects MPEG-TS container accurately")

            try await OfflineMediaRemuxer.remuxMpegTS(
                videoSegments: [
                    .init(url: v1Url, mediaSequence: 4, keyData: nil, ivData: nil, isDiscontinuity: false),
                    .init(url: v2Url, mediaSequence: 5, keyData: keyData, ivData: nil, isDiscontinuity: false)
                ],
                audioSegments: [
                    .init(url: a1Url, mediaSequence: 4, keyData: nil, ivData: nil, isDiscontinuity: false),
                    .init(url: a2Url, mediaSequence: 5, keyData: nil, ivData: nil, isDiscontinuity: false)
                ],
                outputUrl: outUrl
            )

            let kind = OfflineMediaRemuxer.inspectContainer(at: outUrl)
            check(kind == .standardMp4, "Remuxed split MPEG-TS produces standard non-fragmented MP4 (got \(kind))")
            let playable = await OfflineMediaRemuxer.isPlayableStandardMp4(at: outUrl, requireAudio: true)
            check(playable, "Remuxed split MPEG-TS MP4 has playable video + audio tracks in AVURLAsset")
        } catch {
            check(false, "Split MPEG-TS remux threw error: \(error)")
        }
    }

    // MARK: - 3. Real Binary fMP4 (Split Segments + Legacy Broken Concatenated Repair) -> Standard MP4 Tests

    static func testFmp4SplitAndLegacyRepair() async {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("sloosh_fmp4_test_\(UUID().uuidString)")
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        // First create a clean H.264 + AAC source MP4 so we have real coded frames to pack into synthetic fMP4 boxes
        guard let vTs = HlsSegmentShield.buildBlackReplacementTs(width: 640, height: 360, ptsStart90k: 90_000, durationSeconds: 4.0) else {
            check(false, "Failed to build black TS for fMP4 source")
            return
        }
        let aTs = HlsSegmentShield.buildSilentAudioReplacementTs(sampleRateIndex: 3, channelConfig: 2, ptsStart90k: 90_000, durationSeconds: 4.0)
        let vUrl = workDir.appendingPathComponent("src_v.ts")
        let aUrl = workDir.appendingPathComponent("src_a.ts")
        let sourceMp4 = workDir.appendingPathComponent("source.mp4")

        do {
            try vTs.write(to: vUrl)
            try aTs.write(to: aUrl)
            try await OfflineMediaRemuxer.remuxMpegTS(
                videoSegments: [.init(url: vUrl, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false)],
                audioSegments: [.init(url: aUrl, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false)],
                outputUrl: sourceMp4
            )

            // Convert source.mp4 -> segmented fMP4 (using AVAssetWriter outputFileType or manual synthetic moov+moof+mdat)
            let fmp4Bundle = try await buildSyntheticFmp4(from: sourceMp4)

            let seg0Url = workDir.appendingPathComponent("frag0.m4s")
            let seg1Url = workDir.appendingPathComponent("frag1.m4s")
            try fmp4Bundle.frag0.write(to: seg0Url)
            try fmp4Bundle.frag1.write(to: seg1Url)

            check(OfflineMediaRemuxer.inspectContainer(at: seg0Url) == .fragmentedMp4(hasMoov: false), "Detects init-less fMP4 segment")

            // Remux segmented fMP4 -> clean standard MP4
            let cleanFromSegs = workDir.appendingPathComponent("clean_from_fmp4_segs.mp4")
            try await OfflineMediaRemuxer.remuxFmp4(
                videoInitData: fmp4Bundle.initData,
                videoSegments: [
                    .init(url: seg0Url, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false),
                    .init(url: seg1Url, mediaSequence: 1, keyData: nil, ivData: nil, isDiscontinuity: false)
                ],
                outputUrl: cleanFromSegs
            )
            check(OfflineMediaRemuxer.inspectContainer(at: cleanFromSegs) == .standardMp4, "fMP4 segments remux into clean standard MP4")
            let segsPlayable = await OfflineMediaRemuxer.isPlayableStandardMp4(at: cleanFromSegs, requireAudio: true)
            check(segsPlayable, "Clean MP4 from fMP4 segments passes AVURLAsset playability with audio")

            // Simulate the OLD BROKEN DownloadManager file: raw concatenation of init + frag0 + frag1 saved as video.mp4
            let legacyBrokenUrl = workDir.appendingPathComponent("legacy_broken_video.mp4")
            var brokenData = Data()
            brokenData.append(fmp4Bundle.initData)
            brokenData.append(fmp4Bundle.frag0)
            brokenData.append(fmp4Bundle.frag1)
            try brokenData.write(to: legacyBrokenUrl)

            check(OfflineMediaRemuxer.inspectContainer(at: legacyBrokenUrl) == .fragmentedMp4(hasMoov: true), "Detects legacy concatenated fMP4 masquerading as video.mp4")
            let repairedUrl = workDir.appendingPathComponent("repaired.mp4")
            try await OfflineMediaRemuxer.remuxSingleFmp4File(inputUrl: legacyBrokenUrl, outputUrl: repairedUrl)
            check(OfflineMediaRemuxer.inspectContainer(at: repairedUrl) == .standardMp4, "Legacy broken fMP4 repairs cleanly into standard MP4")
            let repairedPlayable = await OfflineMediaRemuxer.isPlayableStandardMp4(at: repairedUrl, requireAudio: true)
            check(repairedPlayable, "Repaired MP4 passes AVURLAsset playability with audio")
        } catch {
            check(false, "fMP4 remux/repair threw error: \(error)")
        }
    }

    // MARK: - 4. UI & Regression Policy Checks

    static func testDownloadsViewUiContracts() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let downloadsViewUrl = root.appendingPathComponent("sloosh/Sources/UI/Downloads/DownloadsView.swift")
        guard let src = try? String(contentsOf: downloadsViewUrl, encoding: .utf8) else {
            check(false, "Unable to read DownloadsView.swift for policy checks")
            return
        }
        check(src.contains("DownloadManager.shared.prepareForPlayback(item: item)"), "DownloadsView prepares and validates downloads before presenting PlayerView")
        if let trailingRange = src.range(of: ".swipeActions(edge: .trailing)") {
            let block = String(src[trailingRange.lowerBound...].prefix(500))
            check(block.contains(".tint(.red)"), "DownloadsView trailing swipe delete action explicitly sets .tint(.red)")
        } else {
            check(false, "DownloadsView trailing swipe action missing")
        }
    }

    // MARK: - Test Binary Synthesis Helpers

    private static func encryptAES128(data: Data, key: Data, sequence: Int) -> Data? {
        var iv = [UInt8](repeating: 0, count: 16)
        var seqBig = UInt64(sequence).bigEndian
        withUnsafeBytes(of: &seqBig) { bytes in
            for i in 0..<min(8, bytes.count) { iv[16 - bytes.count + i] = bytes[i] }
        }
        let bufSize = data.count + kCCBlockSizeAES128
        var out = Data(count: bufSize)
        var outLen: size_t = 0
        let status = key.withUnsafeBytes { kp in
            data.withUnsafeBytes { dp in
                out.withUnsafeMutableBytes { op in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        kp.baseAddress, 16, iv,
                        dp.baseAddress, data.count,
                        op.baseAddress, bufSize, &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.removeSubrange(outLen..<bufSize)
        return out
    }

    private struct SyntheticFmp4Bundle {
        let initData: Data
        let frag0: Data
        let frag1: Data
    }

    private static func buildSyntheticFmp4(from cleanMp4: URL) async throws -> SyntheticFmp4Bundle {
        let asset = AVURLAsset(url: cleanMp4)
        let vTrack = try await asset.loadTracks(withMediaType: .video).first!
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first!

        struct CodedSample {
            let bytes: Data
            let duration: UInt32
            let isSync: Bool
        }
        func collectTrack(_ track: AVAssetTrack, timescale: Int32) throws -> [CodedSample] {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = true
            reader.add(output)
            guard reader.startReading() else {
                throw NSError(domain: "OfflineDownloadsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "AVAssetReader failed to start: \(reader.error?.localizedDescription ?? "unknown")"])
            }
            var list: [CodedSample] = []
            while let sb = output.copyNextSampleBuffer() {
                guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
                let len = CMBlockBufferGetDataLength(bb)
                guard len > 0 else { continue }
                var data = Data(count: len)
                data.withUnsafeMutableBytes { ptr in
                    _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: ptr.baseAddress!)
                }
                let durCM = CMSampleBufferGetDuration(sb)
                let durTicks = UInt32(max(1, Int(CMTimeConvertScale(durCM, timescale: timescale, method: .default).value)))
                let sync = {
                    guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
                          let first = atts.first,
                          let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool else {
                        return true
                    }
                    return !notSync
                }()
                list.append(CodedSample(bytes: data, duration: durTicks, isSync: sync))
            }
            return list
        }

        let vTimescale: UInt32 = 90_000
        let aTimescale: UInt32 = 48_000
        let vSamples = try collectTrack(vTrack, timescale: Int32(vTimescale))
        let aSamples = try collectTrack(aTrack, timescale: Int32(aTimescale))
        guard vSamples.count >= 2, aSamples.count >= 2 else {
            throw NSError(domain: "OfflineDownloadsTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Too few samples read from source.mp4: v=\(vSamples.count) a=\(aSamples.count)"])
        }

        let vFmt = try await vTrack.load(.formatDescriptions).first!
        let vExts = CMFormatDescriptionGetExtensions(vFmt) as? [String: Any]
        let vAtoms = vExts?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]
        let avcC = (vAtoms?["avcC"] as? Data) ?? Data()

        let aFmt = try await aTrack.load(.formatDescriptions).first!
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(aFmt)!.pointee
        let srIndex = [96_000, 88_200, 64_000, 48_000, 44_100].firstIndex(of: Int(asbd.mSampleRate)) ?? 3
        let asc0 = UInt8((2 << 3) | ((srIndex & 0x0E) >> 1))
        let asc1 = UInt8(((srIndex & 0x01) << 7) | ((Int(asbd.mChannelsPerFrame) & 0x0F) << 3))
        let esdsPayload = OfflineMediaRemuxer.makeEsdsMagicCookie(audioSpecificConfig: Data([asc0, asc1]))

        func box(_ type: String, _ payload: Data) -> Data {
            var out = Data()
            appendUInt32(UInt32(8 + payload.count), to: &out)
            out.append(contentsOf: type.utf8.prefix(4))
            out.append(payload)
            return out
        }
        func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ payload: Data) -> Data {
            var p = Data([version, UInt8((flags >> 16) & 0xFF), UInt8((flags >> 8) & 0xFF), UInt8(flags & 0xFF)])
            p.append(payload)
            return box(type, p)
        }
        func appendUInt16(_ v: UInt16, to d: inout Data) {
            var be = v.bigEndian; withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        }
        func appendUInt32(_ v: UInt32, to d: inout Data) {
            var be = v.bigEndian; withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        }
        func appendUInt64(_ v: UInt64, to d: inout Data) {
            var be = v.bigEndian; withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        }

        // Build `ftyp` + `moov` (initData)
        var ftypBody = Data("isom".utf8)
        appendUInt32(512, to: &ftypBody)
        ftypBody.append(contentsOf: "isomiso6mp41".utf8)
        let ftyp = box("ftyp", ftypBody)

        var mvhdBody = Data(count: 96)
        mvhdBody.replaceSubrange(12..<16, with: withUnsafeBytes(of: UInt32(1000).bigEndian) { Data($0) })
        mvhdBody.replaceSubrange(92..<96, with: withUnsafeBytes(of: UInt32(3).bigEndian) { Data($0) })
        let mvhd = fullBox("mvhd", mvhdBody)

        func makeTrak(trackID: UInt32, timescale: UInt32, handler: String, stsdEntry: Data) -> Data {
            var tkhd = Data(count: 80)
            tkhd.replaceSubrange(8..<12, with: withUnsafeBytes(of: trackID.bigEndian) { Data($0) })
            var mdhd = Data(count: 20)
            mdhd.replaceSubrange(8..<12, with: withUnsafeBytes(of: timescale.bigEndian) { Data($0) })
            var hdlr = Data(count: 4)
            hdlr.append(contentsOf: handler.utf8)
            hdlr.append(Data(count: 16))
            var stsdBody = Data()
            appendUInt32(1, to: &stsdBody)
            stsdBody.append(stsdEntry)
            let stsd = fullBox("stsd", stsdBody)
            let stbl = box("stbl", stsd + fullBox("stts", Data(count: 4)) + fullBox("stsc", Data(count: 4)) + fullBox("stsz", Data(count: 8)) + fullBox("stco", Data(count: 4)))
            let minf = box("minf", box("dinf", fullBox("dref", Data(count: 4))) + stbl)
            let mdia = box("mdia", fullBox("mdhd", mdhd) + fullBox("hdlr", hdlr) + minf)
            return box("trak", fullBox("tkhd", flags: 3, tkhd) + mdia)
        }

        var avc1Body = Data(count: 78)
        avc1Body.replaceSubrange(6..<8, with: withUnsafeBytes(of: UInt16(1).bigEndian) { Data($0) })
        avc1Body.replaceSubrange(24..<26, with: withUnsafeBytes(of: UInt16(640).bigEndian) { Data($0) })
        avc1Body.replaceSubrange(26..<28, with: withUnsafeBytes(of: UInt16(360).bigEndian) { Data($0) })
        avc1Body.append(box("avcC", avcC))
        let vTrak = makeTrak(trackID: 1, timescale: vTimescale, handler: "vide", stsdEntry: box("avc1", avc1Body))

        var mp4aBody = Data(count: 28)
        mp4aBody.replaceSubrange(6..<8, with: withUnsafeBytes(of: UInt16(1).bigEndian) { Data($0) })
        mp4aBody.replaceSubrange(16..<18, with: withUnsafeBytes(of: UInt16(2).bigEndian) { Data($0) })
        mp4aBody.replaceSubrange(24..<26, with: withUnsafeBytes(of: UInt16(48_000).bigEndian) { Data($0) })
        mp4aBody.append(fullBox("esds", esdsPayload))
        let aTrak = makeTrak(trackID: 2, timescale: aTimescale, handler: "soun", stsdEntry: box("mp4a", mp4aBody))

        func makeTrex(_ id: UInt32) -> Data {
            var body = Data()
            appendUInt32(id, to: &body)
            appendUInt32(1, to: &body)
            appendUInt32(0, to: &body)
            appendUInt32(0, to: &body)
            appendUInt32(0, to: &body)
            return fullBox("trex", body)
        }
        let mvex = box("mvex", makeTrex(1) + makeTrex(2))
        let initData = ftyp + box("moov", mvhd + vTrak + aTrak + mvex)

        func makeFragment(seq: UInt32, vSlice: ArraySlice<CodedSample>, vTfdt: UInt64, aSlice: ArraySlice<CodedSample>, aTfdt: UInt64) -> Data {
            func makeTraf(trackID: UInt32, tfdt: UInt64, samples: ArraySlice<CodedSample>, dataOffset: UInt32) -> Data {
                var tfhd = Data(); appendUInt32(trackID, to: &tfhd)
                var tfdtBody = Data(); appendUInt64(tfdt, to: &tfdtBody)
                var trun = Data()
                appendUInt32(UInt32(samples.count), to: &trun)
                appendUInt32(dataOffset, to: &trun)
                for s in samples {
                    appendUInt32(s.duration, to: &trun)
                    appendUInt32(UInt32(s.bytes.count), to: &trun)
                    appendUInt32(s.isSync ? 0x0200_0000 : 0x0001_0000, to: &trun)
                }
                // trun flags: data-offset (0x1) + duration (0x100) + size (0x200) + flags (0x400) = 0x701
                return box("traf", fullBox("tfhd", flags: 0x020000, tfhd) + fullBox("tfdt", version: 1, tfdtBody) + fullBox("trun", flags: 0x000701, trun))
            }

            let vBytesLen = vSlice.reduce(0) { $0 + $1.bytes.count }
            // Pass 1 to compute exact moof size
            let mfhd = fullBox("mfhd", withUnsafeBytes(of: seq.bigEndian) { Data($0) })
            let dummyMoof = box("moof", mfhd + makeTraf(trackID: 1, tfdt: vTfdt, samples: vSlice, dataOffset: 0) + makeTraf(trackID: 2, tfdt: aTfdt, samples: aSlice, dataOffset: 0))
            let mdatHeaderLen = 8
            let vDataOffset = UInt32(dummyMoof.count + mdatHeaderLen)
            let aDataOffset = UInt32(dummyMoof.count + mdatHeaderLen + vBytesLen)

            let realMoof = box("moof", mfhd + makeTraf(trackID: 1, tfdt: vTfdt, samples: vSlice, dataOffset: vDataOffset) + makeTraf(trackID: 2, tfdt: aTfdt, samples: aSlice, dataOffset: aDataOffset))
            var mdatPayload = Data()
            for s in vSlice { mdatPayload.append(s.bytes) }
            for s in aSlice { mdatPayload.append(s.bytes) }
            return realMoof + box("mdat", mdatPayload)
        }

        let vMid = max(1, vSamples.count / 2)
        let aMid = max(1, aSamples.count / 2)
        let vSplit0 = vSamples[..<vMid]
        let vSplit1 = vSamples[vMid...]
        let aSplit0 = aSamples[..<aMid]
        let aSplit1 = aSamples[aMid...]

        let vTfdt1 = UInt64(vSplit0.reduce(0) { $0 + Int($1.duration) })
        let aTfdt1 = UInt64(aSplit0.reduce(0) { $0 + Int($1.duration) })

        let frag0 = makeFragment(seq: 1, vSlice: vSplit0, vTfdt: 0, aSlice: aSplit0, aTfdt: 0)
        let frag1 = makeFragment(seq: 2, vSlice: vSplit1, vTfdt: vTfdt1, aSlice: aSplit1, aTfdt: aTfdt1)
        return SyntheticFmp4Bundle(initData: initData, frag0: frag0, frag1: frag1)
    }

    // MARK: - 5. CDN Failover, Manifest Compatibility & Silent-Audio Recovery

    static func testFailoverCompatibilityAndSilentAudioRecovery() async {
        let master = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,URI="https://edge1.interkh.com/hls/a1.m3u8?rt=abc"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover-audio0",NAME="rus0",DEFAULT=YES,URI="https://x-bc.interkh.com/hls/a1.m3u8?rt=abc"
        #EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080,AUDIO="audio0"
        https://edge1.interkh.com/hls/v1.m3u8?rt=abc
        #EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080,AUDIO="failover-audio0"
        https://x-bc.interkh.com/hls/v1.m3u8?rt=abc
        """

        let collected = HlsDownloadPlaylistParser.collectFailoverHosts(
            masterContent: master,
            primaryHost: "edge1.interkh.com",
            mirrorUrls: ["https://mirror2.example.com/v1.m3u8"],
            isCollaps: true
        )
        check(!collected.contains("edge1.interkh.com"), "Failover host list excludes primary host")
        check(collected.first == "x-bc.interkh.com", "Master failover host is prioritized first")
        check(collected.contains("mirror2.example.com"), "Explicit mirror URLs are included in failover hosts")
        check(collected.contains("hye1eaipby4w.interkh.com"), "Collaps default CDN mirrors are appended")

        let segUrl = URL(string: "https://edge1.interkh.com/hls/seg-2-a1.ts?rt=token123&e=999")!
        let plan = HlsDownloadPlaylistParser.buildSegmentRecoveryPlan(
            originalUrl: segUrl,
            failedHost: "edge1.interkh.com",
            failoverHosts: collected,
            isCollaps: true
        )
        check(plan.count >= 4, "Recovery plan builds multiple failover attempts (\(plan.count))")
        check(plan.first?.host == "x-bc.interkh.com", "First recovery attempt immediately switches off failed host")
        check(plan.first?.delayMs == 0, "First alternate-host failover attempt has zero delay")
        check(plan.first?.url.query == "rt=token123&e=999", "Host swap preserves signed query tokens")
        check(plan.contains(where: { $0.stripRefererOrigin }), "Recovery plan includes Referer/Origin-stripped fallback")
        check(plan.last?.host == "edge1.interkh.com" && (plan.last?.delayMs ?? 0) > 0, "Recovery plan includes delayed fresh-DNS retry on original host")

        // Manifest compatibility & legacy JSON backward compatibility
        let segA = HlsDownloadPlaylistParser.ParsedSegment(
            fileName: "v_seg_0.ts", url: segUrl, trackKind: "video", duration: 6.0,
            mediaSequence: 0, initFileName: nil, keyFileName: nil, keyIvHex: nil,
            byteRangeStart: nil, byteRangeLength: nil, isDiscontinuity: false
        )
        let segAudio = HlsDownloadPlaylistParser.ParsedSegment(
            fileName: "a_seg_0.ts", url: segUrl, trackKind: "audio", duration: 6.0,
            mediaSequence: 0, initFileName: nil, keyFileName: nil, keyIvHex: nil,
            byteRangeStart: nil, byteRangeLength: nil, isDiscontinuity: false
        )
        let primaryManifest = DownloadManifest(
            itemId: "kp_5494049",
            segmentUrls: [segUrl, segUrl],
            headers: ["Referer": "https://api.alloha.tv/"],
            keyUrl: nil,
            localDirectory: "downloads/movies/5494049",
            entries: [segA, segAudio],
            isSplitAudio: true,
            isFmp4: false,
            totalDuration: 6.0,
            sourceOrigin: "primary",
            failoverHosts: [],
            isCollaps: false
        )
        let refreshedPrimary = DownloadManifest(
            itemId: "kp_5494049",
            segmentUrls: [segUrl, segUrl],
            headers: ["Referer": "https://api.alloha.tv/"],
            keyUrl: nil,
            localDirectory: "downloads/movies/5494049",
            entries: [segA, segAudio],
            isSplitAudio: true,
            isFmp4: false,
            totalDuration: 6.0,
            sourceOrigin: "primary",
            failoverHosts: [],
            isCollaps: false
        )
        let switchedBackup = DownloadManifest(
            itemId: "kp_5494049",
            segmentUrls: [segUrl, segUrl],
            headers: ["Referer": "https://kinokrad.my/"],
            keyUrl: nil,
            localDirectory: "downloads/movies/5494049",
            entries: [segA, segAudio],
            isSplitAudio: true,
            isFmp4: false,
            totalDuration: 6.0,
            sourceOrigin: "backup",
            failoverHosts: collected,
            isCollaps: true
        )
        check(primaryManifest.isCompatible(with: refreshedPrimary), "Same-source token refresh preserves cached segments")
        check(!primaryManifest.isCompatible(with: switchedBackup), "Primary -> Backup switch flags segments incompatible for cleanup")

        let legacyJson = """
        {
            "itemId": "kp_123",
            "segmentUrls": ["https://edge1.interkh.com/hls/seg-1.ts"],
            "headers": {"Referer": "https://kinokrad.my/"},
            "localDirectory": "downloads/movies/123"
        }
        """
        let decodedLegacy = try? JSONDecoder().decode(DownloadManifest.self, from: Data(legacyJson.utf8))
        check(decodedLegacy != nil, "Legacy manifest.json decodes cleanly without new fields")
        check(decodedLegacy?.isCollaps == true, "Legacy manifest infers isCollaps from Referer/interkh host")

        // End-to-end remux test with HlsSegmentShield.buildSilentAudioReplacementTs
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("sloosh_silent_recovery_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let blackVideoTs = HlsSegmentShield.buildBlackReplacementTs(width: 1280, height: 720, ptsStart90k: 0, durationSeconds: 2.0)
        let silentAudio0 = HlsSegmentShield.buildSilentAudioReplacementTs(sampleRateIndex: 3, channelConfig: 2, ptsStart90k: 0, durationSeconds: 1.0)
        let silentAudio1 = HlsSegmentShield.buildSilentAudioReplacementTs(sampleRateIndex: 3, channelConfig: 2, ptsStart90k: 90_000, durationSeconds: 1.0)
        check(blackVideoTs != nil && (blackVideoTs?.count ?? 0) > 188, "Synthesized black H.264 TS is non-empty")
        check(silentAudio0.count > 188 && silentAudio1.count > 188, "Synthesized silent ADTS AAC TS segments are valid")

        if let blackVideoTs {
            let vUrl = tmpDir.appendingPathComponent("v_seg_0.ts")
            let a0Url = tmpDir.appendingPathComponent("a_seg_0.ts")
            let a1Url = tmpDir.appendingPathComponent("a_seg_1.ts")
            let outMp4 = tmpDir.appendingPathComponent("recovered.mp4")
            try? blackVideoTs.write(to: vUrl)
            try? silentAudio0.write(to: a0Url)
            try? silentAudio1.write(to: a1Url)
            do {
                try await OfflineMediaRemuxer.remuxMpegTS(
                    videoSegments: [OfflineMediaRemuxer.SegmentInput(url: vUrl, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false)],
                    audioSegments: [
                        OfflineMediaRemuxer.SegmentInput(url: a0Url, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false),
                        OfflineMediaRemuxer.SegmentInput(url: a1Url, mediaSequence: 1, keyData: nil, ivData: nil, isDiscontinuity: false)
                    ],
                    outputUrl: outMp4
                )
                let playable = await OfflineMediaRemuxer.isPlayableStandardMp4(at: outMp4, requireAudio: true)
                check(playable, "Split TS with synthesized silent audio replacement remuxes into playable standard MP4")
            } catch {
                check(false, "Split TS remux with silent audio replacement threw: \(error.localizedDescription)")
            }
        }

        // Static contracts on DownloadManager.swift
        let dmPath = "sloosh/Sources/Data/Repositories/DownloadManager.swift"
        if let dmSource = try? String(contentsOfFile: dmPath, encoding: .utf8) {
            check(dmSource.contains("preparingItemIds"), "DownloadManager coalesces concurrent prepare/re-resolve calls")
            check(dmSource.contains("willPerformHTTPRedirection"), "DownloadManager preserves auth/referer headers on HTTP redirects")
            check(dmSource.contains("recoverySession"), "DownloadManager uses ephemeral recoverySession for failover retries")
            check(dmSource.contains("isCompatible(with:"), "DownloadManager checks manifest compatibility before reusing segments")
        } else {
            check(false, "Could not read DownloadManager.swift for static contract checks")
        }
    }
}
