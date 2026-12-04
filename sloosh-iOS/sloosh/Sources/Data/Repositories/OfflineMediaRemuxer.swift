import Foundation
import AVFoundation
import CoreMedia
import CommonCrypto

/// Streaming pure-Swift + CoreMedia/AVAssetWriter remuxer and container validator.
/// Converts downloaded HLS MPEG-TS (muxed or split video+audio) and fragmented MP4 (fMP4)
/// streams into clean, non-fragmented standard MP4 files compatible with AVPlayer and PHPhotoLibrary.
enum OfflineMediaRemuxer {
    enum ContainerKind: Equatable {
        case standardMp4
        case fragmentedMp4(hasMoov: Bool)
        case mpegTS
        case unknown(prefixHex: String)
    }

    struct SegmentInput: Sendable {
        let url: URL
        let mediaSequence: Int
        let keyData: Data?
        let ivData: Data?
        let isDiscontinuity: Bool
    }

    enum RemuxError: LocalizedError {
        case noVideoTrack
        case invalidInput(String)
        case encryptedDrmUnsupported
        case writerFailed(String)
        case validationFailed(String)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack:
                return "Видеодорожка не найдена в загруженных данных."
            case .invalidInput(let detail):
                return "Некорректный формат видеоданных (\(detail))."
            case .encryptedDrmUnsupported:
                return "Защищённый DRM-поток не поддерживается для экспорта."
            case .writerFailed(let detail):
                return "Не удалось собрать MP4-файл (\(detail))."
            case .validationFailed(let detail):
                return "Собранный файл не прошёл проверку воспроизведения (\(detail))."
            }
        }
    }

    // MARK: - AES-128 Decryption & Hex Helpers

    static func hexToData(_ hex: String?) -> Data? {
        guard let hex else { return nil }
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("0x") || clean.hasPrefix("0X") {
            clean = String(clean.dropFirst(2))
        }
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    static func decryptAES128(data: Data, key: Data, sequence: Int, customIv: Data? = nil) -> Data? {
        guard key.count == 16, !data.isEmpty else { return nil }

        var iv = [UInt8](repeating: 0, count: 16)
        if let customIv, customIv.count == 16 {
            customIv.copyBytes(to: &iv, count: 16)
        } else {
            var seqBig = UInt64(max(0, sequence)).bigEndian
            withUnsafeBytes(of: &seqBig) { bytes in
                for i in 0..<min(8, bytes.count) {
                    iv[16 - bytes.count + i] = bytes[i]
                }
            }
        }

        let bufferSize = data.count + kCCBlockSizeAES128
        var decrypted = Data(count: bufferSize)
        var numBytesDecrypted: size_t = 0

        let status = key.withUnsafeBytes { keyPtr in
            data.withUnsafeBytes { dataPtr in
                decrypted.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, 16,
                        iv,
                        dataPtr.baseAddress, data.count,
                        outPtr.baseAddress, bufferSize,
                        &numBytesDecrypted
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        decrypted.removeSubrange(numBytesDecrypted..<bufferSize)
        return decrypted
    }

    static func loadDecryptedSegmentData(_ segment: SegmentInput) throws -> Data {
        let raw = try Data(contentsOf: segment.url)
        if let key = segment.keyData, key.count == 16 {
            if let decrypted = decryptAES128(data: raw, key: key, sequence: segment.mediaSequence, customIv: segment.ivData) {
                return decrypted
            }
        }
        return raw
    }

    // MARK: - Container Inspection & Playability Validation

    static func isIsoBmffData(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let marker = String(data: data.subdata(in: 4..<8), encoding: .ascii) ?? ""
        return ["ftyp", "styp", "moov", "moof", "sidx", "free", "skip", "wide", "mdat"].contains(marker)
    }

    static func isMpegTSData(_ data: Data) -> Bool {
        guard data.count >= 188 else { return false }
        let searchLimit = min(data.count - 188, 188 * 4)
        for i in 0...max(0, searchLimit) {
            if data[i] == 0x47 {
                if i + 376 < data.count {
                    if data[i + 188] == 0x47 && data[i + 376] == 0x47 {
                        return true
                    }
                } else if i + 188 < data.count {
                    if data[i + 188] == 0x47 {
                        return true
                    }
                } else {
                    return true
                }
            }
        }
        return false
    }

    static func inspectContainer(at url: URL) -> ContainerKind {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return .unknown(prefixHex: "unreadable")
        }
        defer { try? fh.close() }

        let fileSize: UInt64
        do {
            fileSize = try fh.seekToEnd()
            try fh.seek(toOffset: 0)
        } catch {
            return .unknown(prefixHex: "seek_error")
        }
        guard fileSize >= 16 else {
            return .unknown(prefixHex: "too_small_\(fileSize)")
        }

        let head = (try? fh.read(upToCount: min(Int(fileSize), 2048))) ?? Data()
        if isMpegTSData(head) {
            return .mpegTS
        }

        if isIsoBmffData(head) {
            var offset: UInt64 = 0
            var hasFtyp = false
            var hasMoov = false
            var hasMoof = false
            var hasStyp = false
            var hasMdat = false
            var boxCount = 0

            while offset + 8 <= fileSize && boxCount < 200_000 {
                boxCount += 1
                do {
                    try fh.seek(toOffset: offset)
                } catch {
                    break
                }
                guard let header = try? fh.read(upToCount: 16), header.count >= 8 else { break }
                let size32 = readUInt32BE(header, at: 0)
                let boxType = readFourCC(header, at: 4)

                var boxSize: UInt64
                if size32 == 1 {
                    guard header.count >= 16 else { break }
                    boxSize = readUInt64BE(header, at: 8)
                    if boxSize < 16 { break }
                } else if size32 == 0 {
                    boxSize = fileSize - offset
                } else {
                    boxSize = UInt64(size32)
                    if boxSize < 8 { break }
                }

                switch boxType {
                case "ftyp": hasFtyp = true
                case "moov": hasMoov = true
                case "moof": hasMoof = true
                case "styp": hasStyp = true
                case "mdat": hasMdat = true
                default: break
                }

                if hasMoof || hasStyp {
                    // Already know it's fragmented; keep scanning only if we haven't seen moov yet
                    if hasMoov {
                        return .fragmentedMp4(hasMoov: true)
                    }
                }

                if boxSize > fileSize - offset {
                    break
                }
                offset += boxSize
            }

            if hasMoof || hasStyp {
                return .fragmentedMp4(hasMoov: hasMoov)
            }
            if hasMoov && hasMdat && (hasFtyp || hasMoov) {
                return .standardMp4
            }
            if hasMoov && !hasMdat {
                return .fragmentedMp4(hasMoov: true)
            }
        }

        let prefixHex = head.prefix(16).map { String(format: "%02x", $0) }.joined()
        return .unknown(prefixHex: prefixHex)
    }

    /// Strictly validates that `url` is a clean, non-fragmented MP4 that AVFoundation can actually play.
    static func isPlayableStandardMp4(at url: URL, requireAudio: Bool = false) async -> Bool {
        guard case .standardMp4 = inspectContainer(at: url) else {
            return false
        }
        let asset = AVURLAsset(url: url)
        do {
            let isPlayable = try await asset.load(.isPlayable)
            guard isPlayable else { return false }
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard !videoTracks.isEmpty else { return false }
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration.isNumeric, duration.seconds > 0.1 else { return false }
            if requireAudio {
                let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                if audioTracks.isEmpty { return false }
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - MPEG-TS → Clean MP4 Remuxer

    private struct QueuedSample {
        let isVideo: Bool
        let dtsSeconds: Double
        let sampleBuffer: CMSampleBuffer
    }

    /// Remuxes MPEG-TS segments (either muxed video+audio in `videoSegments`, or split video+audio)
    /// into a clean standard MP4 at `outputUrl` without re-encoding.
    static func remuxMpegTS(
        videoSegments: [SegmentInput],
        audioSegments: [SegmentInput] = [],
        outputUrl: URL
    ) async throws {
        guard !videoSegments.isEmpty else {
            throw RemuxError.invalidInput("empty TS segments")
        }

        let fm = FileManager.default
        try? fm.removeItem(at: outputUrl)

        let isSplitAudio = !audioSegments.isEmpty

        // Pass 1: Peek initial segments to discover codec format descriptions and shared base PTS
        let probeVideoParser = MpegTSDemuxer(extractVideo: true, extractAudio: !isSplitAudio)
        for seg in videoSegments.prefix(5) {
            let data = try loadDecryptedSegmentData(seg)
            probeVideoParser.feed(data: data, isDiscontinuity: seg.isDiscontinuity)
            if probeVideoParser.videoFormatDescription != nil && (isSplitAudio || probeVideoParser.audioFormatDescription != nil || probeVideoParser.videoPacketsSeen >= 30) {
                break
            }
        }
        probeVideoParser.flush()

        guard let videoFormatDesc = probeVideoParser.videoFormatDescription else {
            throw RemuxError.noVideoTrack
        }

        var audioFormatDesc: CMAudioFormatDescription? = probeVideoParser.audioFormatDescription
        var firstAudioPts90k: Int64? = probeVideoParser.firstAudioPts90k

        if isSplitAudio {
            let probeAudioParser = MpegTSDemuxer(extractVideo: false, extractAudio: true)
            for seg in audioSegments.prefix(5) {
                let data = try loadDecryptedSegmentData(seg)
                probeAudioParser.feed(data: data, isDiscontinuity: seg.isDiscontinuity)
                if probeAudioParser.audioFormatDescription != nil {
                    break
                }
            }
            probeAudioParser.flush()
            audioFormatDesc = probeAudioParser.audioFormatDescription
            firstAudioPts90k = probeAudioParser.firstAudioPts90k
        }

        let firstVideoDts90k = probeVideoParser.firstVideoDts90k ?? 0
        let sharedBasePts90k: Int64 = {
            if let aPts = firstAudioPts90k {
                // Only align to shared base if both tracks live in the same PTS epoch (within 10 seconds)
                if abs(aPts - firstVideoDts90k) < 90_000 * 10 {
                    return min(firstVideoDts90k, aPts)
                }
            }
            return firstVideoDts90k
        }()
        let audioBasePts90k: Int64 = {
            if let aPts = firstAudioPts90k, abs(aPts - firstVideoDts90k) >= 90_000 * 10 {
                return aPts
            }
            return sharedBasePts90k
        }()

        // Pass 2: Configure AVAssetWriter (lossless passthrough)
        let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatDesc)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw RemuxError.writerFailed("cannot add video input")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput? = nil
        if let audioFormatDesc {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormatDesc)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let muxState = WriterInterleaver(writer: writer, videoInput: videoInput, audioInput: audioInput)

        let videoDemuxer = MpegTSDemuxer(
            extractVideo: true,
            extractAudio: !isSplitAudio && audioInput != nil,
            videoBasePts90k: sharedBasePts90k,
            audioBasePts90k: audioBasePts90k
        )
        videoDemuxer.onVideoSample = { sb, dtsSec in
            muxState.enqueue(QueuedSample(isVideo: true, dtsSeconds: dtsSec, sampleBuffer: sb))
        }
        videoDemuxer.onAudioSample = { sb, ptsSec in
            muxState.enqueue(QueuedSample(isVideo: false, dtsSeconds: ptsSec, sampleBuffer: sb))
        }

        if isSplitAudio && audioInput != nil {
            let audioDemuxer = MpegTSDemuxer(
                extractVideo: false,
                extractAudio: true,
                videoBasePts90k: sharedBasePts90k,
                audioBasePts90k: audioBasePts90k
            )
            audioDemuxer.onAudioSample = { sb, ptsSec in
                muxState.enqueue(QueuedSample(isVideo: false, dtsSeconds: ptsSec, sampleBuffer: sb))
            }

            var vIdx = 0
            var aIdx = 0
            while vIdx < videoSegments.count || aIdx < audioSegments.count {
                try Task.checkCancellation()

                if vIdx < videoSegments.count && (aIdx >= audioSegments.count || videoDemuxer.lastEmittedVideoSec <= audioDemuxer.lastEmittedAudioSec) {
                    let seg = videoSegments[vIdx]
                    vIdx += 1
                    let data = try loadDecryptedSegmentData(seg)
                    videoDemuxer.feed(data: data, isDiscontinuity: seg.isDiscontinuity)
                } else if aIdx < audioSegments.count {
                    let seg = audioSegments[aIdx]
                    aIdx += 1
                    let data = try loadDecryptedSegmentData(seg)
                    audioDemuxer.feed(data: data, isDiscontinuity: seg.isDiscontinuity)
                }

                try muxState.drainInterleaved(flushAll: false)
            }
            videoDemuxer.flush()
            audioDemuxer.flush()
            try muxState.drainInterleaved(flushAll: true)
        } else {
            for seg in videoSegments {
                try Task.checkCancellation()
                let data = try loadDecryptedSegmentData(seg)
                videoDemuxer.feed(data: data, isDiscontinuity: seg.isDiscontinuity)
                try muxState.drainInterleaved(flushAll: false)
            }
            videoDemuxer.flush()
            try muxState.drainInterleaved(flushAll: true)
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            try? fm.removeItem(at: outputUrl)
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)")
        }
        guard muxState.writtenVideoFrames > 0 else {
            try? fm.removeItem(at: outputUrl)
            throw RemuxError.noVideoTrack
        }
    }

    // MARK: - Fragmented MP4 (fMP4) → Clean Standard MP4 Remuxer

    /// Remuxes segmented fMP4 (muxed or split video+audio) into a clean non-fragmented standard MP4.
    static func remuxFmp4(
        videoInitData: Data,
        videoSegments: [SegmentInput],
        audioInitData: Data? = nil,
        audioSegments: [SegmentInput] = [],
        outputUrl: URL
    ) async throws {
        guard !videoSegments.isEmpty else {
            throw RemuxError.invalidInput("empty fMP4 segments")
        }

        let fm = FileManager.default
        try? fm.removeItem(at: outputUrl)

        let isSplitAudio = audioInitData != nil && !audioSegments.isEmpty

        let videoMoov = try Fmp4MoovParser.parse(initData: videoInitData)
        guard let initialVideoTrack = videoMoov.videoTrack else {
            throw RemuxError.noVideoTrack
        }
        let audioMoov = isSplitAudio ? try? Fmp4MoovParser.parse(initData: audioInitData!) : nil
        let initialAudioTrack = isSplitAudio ? audioMoov?.audioTrack : videoMoov.audioTrack

        // Handle avc3/hev1 in-band SPS/PPS if init moov lacked format description
        var resolvedVideoFormat = initialVideoTrack.formatDescription
        if resolvedVideoFormat == nil, let firstSeg = videoSegments.first {
            let firstData = try loadDecryptedSegmentData(firstSeg)
            resolvedVideoFormat = Fmp4FragmentReader.extractInBandVideoFormat(
                from: firstData,
                track: initialVideoTrack,
                trex: videoMoov.trexByTrackId[initialVideoTrack.trackID]
            )
        }
        guard let videoFormatDesc = resolvedVideoFormat else {
            throw RemuxError.invalidInput("missing video format description in moov")
        }

        // Probe first fragment decode times so both tracks normalize cleanly to 0
        let firstVideoBaseSec: Double = {
            guard let firstSeg = videoSegments.first,
                  let data = try? loadDecryptedSegmentData(firstSeg) else { return 0 }
            return Fmp4FragmentReader.firstDecodeTimeSeconds(
                in: data,
                trackID: initialVideoTrack.trackID,
                timescale: initialVideoTrack.timescale
            ) ?? 0
        }()
        let firstAudioBaseSec: Double? = {
            guard let aTrack = initialAudioTrack else { return nil }
            let seg = isSplitAudio ? audioSegments.first : videoSegments.first
            guard let seg, let data = try? loadDecryptedSegmentData(seg) else { return nil }
            return Fmp4FragmentReader.firstDecodeTimeSeconds(
                in: data,
                trackID: aTrack.trackID,
                timescale: aTrack.timescale
            )
        }()

        let sharedVideoOriginSec: Double = {
            if let aSec = firstAudioBaseSec, abs(aSec - firstVideoBaseSec) < 10.0 {
                return min(firstVideoBaseSec, aSec)
            }
            return firstVideoBaseSec
        }()
        let sharedAudioOriginSec: Double = {
            if let aSec = firstAudioBaseSec, abs(aSec - firstVideoBaseSec) >= 10.0 {
                return aSec
            }
            return sharedVideoOriginSec
        }()

        let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatDesc)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw RemuxError.writerFailed("cannot add fMP4 video input")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput? = nil
        if let aTrack = initialAudioTrack, let aFmt = aTrack.formatDescription {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFmt)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let muxState = WriterInterleaver(writer: writer, videoInput: videoInput, audioInput: audioInput)
        var videoTrackCursor = Fmp4TrackTimeline(
            track: initialVideoTrack,
            formatDescription: videoFormatDesc,
            trex: videoMoov.trexByTrackId[initialVideoTrack.trackID],
            originSeconds: sharedVideoOriginSec
        )
        var audioTrackCursor: Fmp4TrackTimeline? = initialAudioTrack.flatMap { aTrack in
            guard let aFmt = aTrack.formatDescription, audioInput != nil else { return nil }
            let trex = isSplitAudio ? audioMoov?.trexByTrackId[aTrack.trackID] : videoMoov.trexByTrackId[aTrack.trackID]
            return Fmp4TrackTimeline(
                track: aTrack,
                formatDescription: aFmt,
                trex: trex,
                originSeconds: sharedAudioOriginSec
            )
        }

        if isSplitAudio, var aCursor = audioTrackCursor {
            var vIdx = 0
            var aIdx = 0
            while vIdx < videoSegments.count || aIdx < audioSegments.count {
                try Task.checkCancellation()
                if vIdx < videoSegments.count && (aIdx >= audioSegments.count || videoTrackCursor.lastEmittedSec <= aCursor.lastEmittedSec) {
                    let seg = videoSegments[vIdx]
                    vIdx += 1
                    let data = try loadDecryptedSegmentData(seg)
                    var nilAudio: Fmp4TrackTimeline? = nil
                    Fmp4FragmentReader.extractSamples(
                        from: data,
                        videoTimeline: &videoTrackCursor,
                        audioTimeline: &nilAudio
                    ) { sample in
                        muxState.enqueue(sample)
                    }
                } else if aIdx < audioSegments.count {
                    let seg = audioSegments[aIdx]
                    aIdx += 1
                    let data = try loadDecryptedSegmentData(seg)
                    var optAudio: Fmp4TrackTimeline? = aCursor
                    Fmp4FragmentReader.extractAudioOnlySamples(
                        from: data,
                        audioTimeline: &optAudio
                    ) { sample in
                        muxState.enqueue(sample)
                    }
                    if let updated = optAudio { aCursor = updated }
                }
                try muxState.drainInterleaved(flushAll: false)
            }
            audioTrackCursor = aCursor
        } else {
            for seg in videoSegments {
                try Task.checkCancellation()
                let data = try loadDecryptedSegmentData(seg)
                Fmp4FragmentReader.extractSamples(
                    from: data,
                    videoTimeline: &videoTrackCursor,
                    audioTimeline: &audioTrackCursor
                ) { sample in
                    muxState.enqueue(sample)
                }
                try muxState.drainInterleaved(flushAll: false)
            }
        }

        try muxState.drainInterleaved(flushAll: true)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            try? fm.removeItem(at: outputUrl)
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "fMP4 finishWriting failed")
        }
        guard muxState.writtenVideoFrames > 0 else {
            try? fm.removeItem(at: outputUrl)
            throw RemuxError.noVideoTrack
        }
    }

    /// Streams a single concatenated fragmented MP4 file (e.g. a legacy broken `video.mp4`)
    /// box-by-box from disk and remuxes it into a clean standard MP4 at `outputUrl`.
    static func remuxSingleFmp4File(inputUrl: URL, outputUrl: URL) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: outputUrl)

        let fh = try FileHandle(forReadingFrom: inputUrl)
        defer { try? fh.close() }

        let fileSize = try fh.seekToEnd()
        try fh.seek(toOffset: 0)

        // 1. Scan top-level boxes to find `moov` and list `(moofOffset, moofSize, mdatOffset, mdatSize)` pairs
        var moovData: Data? = nil
        struct FragmentSpan {
            let segmentStart: UInt64
            let moofOffset: UInt64
            let moofSize: UInt64
            let mdatOffset: UInt64
            let mdatSize: UInt64
        }
        var fragments: [FragmentSpan] = []

        var offset: UInt64 = 0
        var currentSegmentStart: UInt64 = 0
        var pendingMoof: (offset: UInt64, size: UInt64)? = nil

        while offset + 8 <= fileSize {
            try fh.seek(toOffset: offset)
            guard let header = try fh.read(upToCount: 16), header.count >= 8 else { break }
            let size32 = readUInt32BE(header, at: 0)
            let boxType = readFourCC(header, at: 4)
            let boxSize: UInt64
            if size32 == 1 {
                guard header.count >= 16 else { break }
                boxSize = readUInt64BE(header, at: 8)
                if boxSize < 16 { break }
            } else if size32 == 0 {
                boxSize = fileSize - offset
            } else {
                boxSize = UInt64(size32)
                if boxSize < 8 { break }
            }
            if boxSize > fileSize - offset { break }

            if boxType == "moov" && moovData == nil {
                try fh.seek(toOffset: offset)
                moovData = try fh.read(upToCount: Int(boxSize))
            } else if boxType == "styp" || boxType == "sidx" {
                if pendingMoof == nil {
                    currentSegmentStart = offset
                }
            } else if boxType == "moof" {
                if currentSegmentStart == 0 || pendingMoof != nil {
                    currentSegmentStart = offset
                }
                pendingMoof = (offset, boxSize)
            } else if boxType == "mdat", let moof = pendingMoof {
                fragments.append(FragmentSpan(
                    segmentStart: currentSegmentStart,
                    moofOffset: moof.offset,
                    moofSize: moof.size,
                    mdatOffset: offset,
                    mdatSize: boxSize
                ))
                pendingMoof = nil
                currentSegmentStart = offset + boxSize
            }

            offset += boxSize
        }

        guard let moovData, !fragments.isEmpty else {
            throw RemuxError.invalidInput("missing moov or moof/mdat fragments")
        }

        let moov = try Fmp4MoovParser.parse(initData: moovData)
        guard let videoTrack = moov.videoTrack else {
            throw RemuxError.noVideoTrack
        }
        let audioTrack = moov.audioTrack

        // Read fragment preserving any small inter-box gap (e.g. emsg/free) between moof and mdat so data_offset stays exact
        func readFragmentData(_ span: FragmentSpan) throws -> Data {
            let moofEnd = span.moofOffset + span.moofSize
            let gap = span.mdatOffset >= moofEnd ? (span.mdatOffset - moofEnd) : 0
            if span.mdatOffset >= moofEnd && gap < 1_048_576 {
                let contiguousLen = Int((span.mdatOffset + span.mdatSize) - span.moofOffset)
                try fh.seek(toOffset: span.moofOffset)
                return (try fh.read(upToCount: contiguousLen)) ?? Data()
            }
            let totalLen = Int(span.moofSize + span.mdatSize)
            var buf = Data()
            buf.reserveCapacity(totalLen)
            try fh.seek(toOffset: span.moofOffset)
            if let moofBytes = try fh.read(upToCount: Int(span.moofSize)) {
                buf.append(moofBytes)
            }
            try fh.seek(toOffset: span.mdatOffset)
            if let mdatBytes = try fh.read(upToCount: Int(span.mdatSize)) {
                buf.append(mdatBytes)
            }
            return buf
        }

        let firstFragData = try readFragmentData(fragments[0])
        let resolvedVideoFormat = videoTrack.formatDescription
            ?? Fmp4FragmentReader.extractInBandVideoFormat(
                from: firstFragData,
                track: videoTrack,
                trex: moov.trexByTrackId[videoTrack.trackID]
            )
        guard let videoFormatDesc = resolvedVideoFormat else {
            throw RemuxError.invalidInput("no video format description")
        }

        let firstVideoBaseSec = Fmp4FragmentReader.firstDecodeTimeSeconds(
            in: firstFragData,
            trackID: videoTrack.trackID,
            timescale: videoTrack.timescale
        ) ?? 0
        let firstAudioBaseSec = audioTrack.flatMap {
            Fmp4FragmentReader.firstDecodeTimeSeconds(
                in: firstFragData,
                trackID: $0.trackID,
                timescale: $0.timescale
            )
        }
        let sharedOrigin = firstAudioBaseSec.map { abs($0 - firstVideoBaseSec) < 10.0 ? min(firstVideoBaseSec, $0) : firstVideoBaseSec } ?? firstVideoBaseSec
        let audioOrigin = firstAudioBaseSec.map { abs($0 - firstVideoBaseSec) >= 10.0 ? $0 : sharedOrigin } ?? sharedOrigin

        let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatDesc)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw RemuxError.writerFailed("cannot add video input")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput? = nil
        if let aTrack = audioTrack, let aFmt = aTrack.formatDescription {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFmt)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let muxState = WriterInterleaver(writer: writer, videoInput: videoInput, audioInput: audioInput)
        var videoTimeline = Fmp4TrackTimeline(
            track: videoTrack,
            formatDescription: videoFormatDesc,
            trex: moov.trexByTrackId[videoTrack.trackID],
            originSeconds: sharedOrigin
        )
        var audioTimeline: Fmp4TrackTimeline? = audioTrack.flatMap { aTrack in
            guard let aFmt = aTrack.formatDescription, audioInput != nil else { return nil }
            return Fmp4TrackTimeline(
                track: aTrack,
                formatDescription: aFmt,
                trex: moov.trexByTrackId[aTrack.trackID],
                originSeconds: audioOrigin
            )
        }

        for (index, span) in fragments.enumerated() {
            try Task.checkCancellation()
            let fragData = (index == 0) ? firstFragData : try readFragmentData(span)
            Fmp4FragmentReader.extractSamples(
                from: fragData,
                videoTimeline: &videoTimeline,
                audioTimeline: &audioTimeline
            ) { sample in
                muxState.enqueue(sample)
            }
            try muxState.drainInterleaved(flushAll: false)
        }

        try muxState.drainInterleaved(flushAll: true)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed, muxState.writtenVideoFrames > 0 else {
            try? fm.removeItem(at: outputUrl)
            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "repair finishWriting failed")
        }
    }

    // MARK: - Writer Interleaver

    private final class WriterInterleaver {
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let audioInput: AVAssetWriterInput?

        private var videoQueue: [QueuedSample] = []
        private var audioQueue: [QueuedSample] = []
        private var videoHead = 0
        private var audioHead = 0
        private(set) var writtenVideoFrames = 0
        private(set) var writtenAudioFrames = 0

        init(writer: AVAssetWriter, videoInput: AVAssetWriterInput, audioInput: AVAssetWriterInput?) {
            self.writer = writer
            self.videoInput = videoInput
            self.audioInput = audioInput
        }

        func enqueue(_ sample: QueuedSample) {
            if sample.isVideo {
                videoQueue.append(sample)
            } else if audioInput != nil {
                audioQueue.append(sample)
            }
        }

        func drainInterleaved(flushAll: Bool) throws {
            let hasAudio = audioInput != nil

            while true {
                guard writer.status == .writing else {
                    throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "writer aborted")
                }

                let hasV = videoHead < videoQueue.count
                let hasA = hasAudio && audioHead < audioQueue.count

                if !hasV && !hasA {
                    break
                }

                if !flushAll && hasAudio && (!hasV || !hasA) {
                    // Wait until the lagging track also has samples unless one queue grows large
                    let pendingV = videoQueue.count - videoHead
                    let pendingA = audioQueue.count - audioHead
                    if pendingV < 180 && pendingA < 400 {
                        break
                    }
                }

                let pickVideo: Bool
                if hasV && hasA {
                    pickVideo = videoQueue[videoHead].dtsSeconds <= audioQueue[audioHead].dtsSeconds
                } else {
                    pickVideo = hasV
                }

                if pickVideo {
                    if videoInput.isReadyForMoreMediaData {
                        let sample = videoQueue[videoHead]
                        videoHead += 1
                        if !videoInput.append(sample.sampleBuffer) {
                            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "video append failed")
                        }
                        writtenVideoFrames += 1
                    } else if hasA, let aIn = audioInput, aIn.isReadyForMoreMediaData {
                        let sample = audioQueue[audioHead]
                        audioHead += 1
                        if !aIn.append(sample.sampleBuffer) {
                            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "audio append failed")
                        }
                        writtenAudioFrames += 1
                    } else {
                        try waitBrieflyForWriter()
                    }
                } else if let aIn = audioInput {
                    if aIn.isReadyForMoreMediaData {
                        let sample = audioQueue[audioHead]
                        audioHead += 1
                        if !aIn.append(sample.sampleBuffer) {
                            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "audio append failed")
                        }
                        writtenAudioFrames += 1
                    } else if hasV && videoInput.isReadyForMoreMediaData {
                        let sample = videoQueue[videoHead]
                        videoHead += 1
                        if !videoInput.append(sample.sampleBuffer) {
                            throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "video append failed")
                        }
                        writtenVideoFrames += 1
                    } else {
                        try waitBrieflyForWriter()
                    }
                }
            }

            if videoHead > 64 {
                videoQueue.removeFirst(videoHead)
                videoHead = 0
            } else if videoHead == videoQueue.count {
                videoQueue.removeAll(keepingCapacity: true)
                videoHead = 0
            }
            if audioHead > 64 {
                audioQueue.removeFirst(audioHead)
                audioHead = 0
            } else if audioHead == audioQueue.count {
                audioQueue.removeAll(keepingCapacity: true)
                audioHead = 0
            }
        }

        private func waitBrieflyForWriter() throws {
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                if writer.status != .writing {
                    throw RemuxError.writerFailed(writer.error?.localizedDescription ?? "writer status changed while waiting")
                }
                if videoInput.isReadyForMoreMediaData || (audioInput?.isReadyForMoreMediaData == true) {
                    return
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            throw RemuxError.writerFailed("writer stalled waiting for input readiness")
        }
    }

    // MARK: - Streaming MPEG-TS Demuxer (H.264 / HEVC + ADTS AAC)

    private final class MpegTSDemuxer {
        private static let adtsSampleRates: [Int] = [
            96_000, 88_200, 64_000, 48_000, 44_100, 32_000,
            24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350
        ]

        let extractVideo: Bool
        let extractAudio: Bool
        let videoBasePts90k: Int64
        let audioBasePts90k: Int64

        var onVideoSample: ((CMSampleBuffer, Double) -> Void)?
        var onAudioSample: ((CMSampleBuffer, Double) -> Void)?

        private(set) var videoFormatDescription: CMVideoFormatDescription?
        private(set) var audioFormatDescription: CMAudioFormatDescription?
        private(set) var firstVideoDts90k: Int64?
        private(set) var firstAudioPts90k: Int64?
        private(set) var videoPacketsSeen = 0
        private(set) var lastEmittedVideoSec: Double = 0
        private(set) var lastEmittedAudioSec: Double = 0

        private var pmtPid: Int?
        private var videoPid: Int?
        private var videoStreamType: UInt8 = 0 // 0x1B = H.264, 0x24 = HEVC
        private var audioPid: Int?
        private var audioStreamType: UInt8 = 0 // 0x0F = ADTS AAC

        private var videoPesBuffer = Data()
        private var audioPesBuffer = Data()
        private var audioAdtsCarry = Data()

        // H.264 / HEVC parameter sets
        private var latestVps: Data?
        private var latestSps: Data?
        private var latestPps: Data?
        private var hasEmittedVideoKeyframe = false

        // Timestamp continuity (90 kHz ticks)
        private var videoDiscontinuityOffset: Int64 = 0
        private var lastRawVideoDts: Int64?
        private var lastNormalizedVideoDts: Int64 = -1
        private var lastVideoFrameDuration: Int64 = 3750 // ~24fps fallback

        private struct PendingVideoFrame {
            let avccData: Data
            let formatDescription: CMVideoFormatDescription
            let pts90k: Int64
            let dts90k: Int64
            let isKeyframe: Bool
        }
        private var pendingVideoFrame: PendingVideoFrame?

        private var audioDiscontinuityOffset: Int64 = 0
        private var lastRawAudioPts: Int64?
        private var nextAudioPts90k: Int64?
        private var audioSampleRate: Int = 48_000
        private var audioChannels: Int = 2
        private var audioProfileObjType: Int = 2
        private var audioSrIndex: Int = 3

        init(
            extractVideo: Bool,
            extractAudio: Bool,
            videoBasePts90k: Int64 = 0,
            audioBasePts90k: Int64 = 0
        ) {
            self.extractVideo = extractVideo
            self.extractAudio = extractAudio
            self.videoBasePts90k = videoBasePts90k
            self.audioBasePts90k = audioBasePts90k
        }

        func feed(data: Data, isDiscontinuity: Bool) {
            if isDiscontinuity {
                flushPesBuffers()
                audioAdtsCarry.removeAll(keepingCapacity: true)
            }
            guard data.count >= 188 else { return }

            let syncLimit = min(data.count - 188, 188 * 4)
            var offset = -1
            for i in 0...max(0, syncLimit) {
                if data[i] == 0x47 && (i + 188 >= data.count || data[i + 188] == 0x47) {
                    offset = i
                    break
                }
            }
            guard offset >= 0 else { return }

            while offset + 188 <= data.count {
                if data[offset] != 0x47 {
                    // Resync if corruption occurred
                    offset += 1
                    continue
                }
                let b1 = data[offset + 1]
                let pusi = (b1 & 0x40) != 0
                let pid = (Int(b1 & 0x1F) << 8) | Int(data[offset + 2])
                let afc = (data[offset + 3] >> 4) & 0x03

                if afc == 0 || afc == 2 {
                    offset += 188
                    continue
                }

                var payloadPos = offset + 4
                if afc == 3 {
                    guard payloadPos < offset + 188 else { offset += 188; continue }
                    let afLen = Int(data[payloadPos])
                    payloadPos += 1 + afLen
                }
                let packetEnd = offset + 188
                guard payloadPos < packetEnd else { offset += 188; continue }

                if pid == 0 && pusi {
                    parsePAT(data: data, payloadPos: payloadPos, packetEnd: packetEnd)
                } else if let pmtPid, pid == pmtPid && pusi {
                    parsePMT(data: data, payloadPos: payloadPos, packetEnd: packetEnd)
                } else if extractVideo, let vPid = videoPid, pid == vPid {
                    if pusi {
                        if !videoPesBuffer.isEmpty {
                            processVideoPes(videoPesBuffer)
                            videoPesBuffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if pusi || !videoPesBuffer.isEmpty {
                        videoPesBuffer.append(data[payloadPos..<packetEnd])
                    }
                } else if extractAudio, let aPid = audioPid, pid == aPid {
                    if pusi {
                        if !audioPesBuffer.isEmpty {
                            processAudioPes(audioPesBuffer)
                            audioPesBuffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if pusi || !audioPesBuffer.isEmpty {
                        audioPesBuffer.append(data[payloadPos..<packetEnd])
                    }
                }

                offset += 188
            }
        }

        func flush() {
            flushPesBuffers()
            if let last = pendingVideoFrame {
                emitVideoFrame(last, duration90k: max(1, lastVideoFrameDuration))
                pendingVideoFrame = nil
            }
        }

        private func flushPesBuffers() {
            if !videoPesBuffer.isEmpty {
                processVideoPes(videoPesBuffer)
                videoPesBuffer.removeAll(keepingCapacity: true)
            }
            if !audioPesBuffer.isEmpty {
                processAudioPes(audioPesBuffer)
                audioPesBuffer.removeAll(keepingCapacity: true)
            }
        }

        private func parsePAT(data: Data, payloadPos: Int, packetEnd: Int) {
            let ptr = Int(data[payloadPos])
            let secStart = payloadPos + 1 + ptr
            guard secStart + 12 <= packetEnd, data[secStart] == 0x00 else { return }
            let secLen = (Int(data[secStart + 1] & 0x0F) << 8) | Int(data[secStart + 2])
            let end = min(packetEnd, secStart + 3 + max(0, secLen - 4))
            var p = secStart + 8
            while p + 4 <= end {
                let prog = (Int(data[p]) << 8) | Int(data[p + 1])
                let pid = (Int(data[p + 2] & 0x1F) << 8) | Int(data[p + 3])
                if prog != 0 {
                    pmtPid = pid
                    return
                }
                p += 4
            }
        }

        private func parsePMT(data: Data, payloadPos: Int, packetEnd: Int) {
            let ptr = Int(data[payloadPos])
            let secStart = payloadPos + 1 + ptr
            guard secStart + 12 <= packetEnd, data[secStart] == 0x02 else { return }
            let secLen = (Int(data[secStart + 1] & 0x0F) << 8) | Int(data[secStart + 2])
            let progInfoLen = (Int(data[secStart + 10] & 0x0F) << 8) | Int(data[secStart + 11])
            let end = min(packetEnd, secStart + 3 + max(0, secLen - 4))
            var p = secStart + 12 + progInfoLen
            while p + 5 <= end {
                let st = data[p]
                let ePid = (Int(data[p + 1] & 0x1F) << 8) | Int(data[p + 2])
                let esInfoLen = (Int(data[p + 3] & 0x0F) << 8) | Int(data[p + 4])
                if st == 0x1B || st == 0x24 {
                    videoPid = ePid
                    videoStreamType = st
                } else if st == 0x0F {
                    audioPid = ePid
                    audioStreamType = st
                }
                p += 5 + esInfoLen
            }
        }

        private func parsePesHeader(_ pes: Data) -> (pts90k: Int64?, dts90k: Int64?, payloadOffset: Int)? {
            guard pes.count >= 9,
                  pes[0] == 0x00, pes[1] == 0x00, pes[2] == 0x01 else {
                return nil
            }
            let flags = (pes[7] >> 6) & 0x03
            let headerDataLen = Int(pes[8])
            let payloadOffset = 9 + headerDataLen
            guard payloadOffset <= pes.count else { return nil }

            var pts: Int64? = nil
            var dts: Int64? = nil
            if (flags == 0x02 || flags == 0x03), pes.count >= 14 {
                pts = readPts90k(pes, at: 9)
            }
            if flags == 0x03, pes.count >= 19 {
                dts = readPts90k(pes, at: 14)
            }
            return (pts, dts, payloadOffset)
        }

        private func readPts90k(_ data: Data, at pos: Int) -> Int64 {
            let p0 = Int64((data[pos] >> 1) & 0x07) << 30
            let p1 = Int64(data[pos + 1]) << 22
            let p2 = Int64((data[pos + 2] >> 1) & 0x7F) << 15
            let p3 = Int64(data[pos + 3]) << 7
            let p4 = Int64((data[pos + 4] >> 1) & 0x7F)
            return p0 | p1 | p2 | p3 | p4
        }

        private func processVideoPes(_ pes: Data) {
            guard let header = parsePesHeader(pes) else { return }
            let payload = pes.subdata(in: header.payloadOffset..<pes.count)
            guard !payload.isEmpty else { return }

            let nalus = splitAnnexBNalus(payload)
            guard !nalus.isEmpty else { return }

            let isHevc = (videoStreamType == 0x24)
            var isKeyframe = false
            var avccPayload = Data()
            var paramSetsChanged = false

            for nalu in nalus {
                guard !nalu.isEmpty else { continue }
                if isHevc {
                    let naluType = (nalu[0] >> 1) & 0x3F
                    switch naluType {
                    case 32:
                        if latestVps != nalu { latestVps = nalu; paramSetsChanged = true }
                        continue
                    case 33:
                        if latestSps != nalu { latestSps = nalu; paramSetsChanged = true }
                        continue
                    case 34:
                        if latestPps != nalu { latestPps = nalu; paramSetsChanged = true }
                        continue
                    case 35, 38: // AUD, Filler
                        continue
                    case 19, 20, 21: // IDR / CRA
                        isKeyframe = true
                    default:
                        break
                    }
                } else {
                    let naluType = nalu[0] & 0x1F
                    switch naluType {
                    case 7:
                        if latestSps != nalu { latestSps = nalu; paramSetsChanged = true }
                        continue
                    case 8:
                        if latestPps != nalu { latestPps = nalu; paramSetsChanged = true }
                        continue
                    case 9, 12: // AUD, Filler
                        continue
                    case 5: // IDR
                        isKeyframe = true
                    default:
                        break
                    }
                }

                var lenBE = UInt32(nalu.count).bigEndian
                withUnsafeBytes(of: &lenBE) { avccPayload.append(contentsOf: $0) }
                avccPayload.append(nalu)
            }

            if paramSetsChanged || videoFormatDescription == nil {
                if isHevc, let vps = latestVps, let sps = latestSps, let pps = latestPps {
                    videoFormatDescription = makeHevcFormatDescription(vps: vps, sps: sps, pps: pps)
                } else if !isHevc, let sps = latestSps, let pps = latestPps {
                    videoFormatDescription = makeH264FormatDescription(sps: sps, pps: pps)
                }
            }

            guard let formatDesc = videoFormatDescription, !avccPayload.isEmpty else { return }

            let rawPts = header.pts90k ?? header.dts90k ?? ((lastRawVideoDts ?? 0) + lastVideoFrameDuration)
            let rawDts = header.dts90k ?? rawPts

            if firstVideoDts90k == nil {
                firstVideoDts90k = rawDts
            }
            videoPacketsSeen += 1

            // Wait until first keyframe before writing to AVAssetWriter (probe mode still records format & base PTS)
            if onVideoSample == nil { return }
            if !hasEmittedVideoKeyframe {
                if !isKeyframe { return }
                hasEmittedVideoKeyframe = true
            }

            // Handle 33-bit wraparound or HLS discontinuity timestamp jumps
            if let prevRaw = lastRawVideoDts {
                let delta = rawDts - prevRaw
                let wrapThreshold: Int64 = 1 << 32
                if delta < -wrapThreshold {
                    videoDiscontinuityOffset += (1 << 33)
                } else if delta < -90_000 || delta > 90_000 * 10 {
                    let expectedNext = (prevRaw + videoDiscontinuityOffset) + max(1, lastVideoFrameDuration)
                    videoDiscontinuityOffset = expectedNext - rawDts
                }
            }
            lastRawVideoDts = rawDts

            var normDts = (rawDts + videoDiscontinuityOffset) - videoBasePts90k
            var normPts = (rawPts + videoDiscontinuityOffset) - videoBasePts90k
            if normDts < 0 {
                let shift = -normDts
                normDts += shift
                normPts += shift
            }
            if normDts <= lastNormalizedVideoDts {
                let nudge = (lastNormalizedVideoDts + 1) - normDts
                normDts += nudge
                normPts += nudge
            }
            if normPts < normDts {
                normPts = normDts
            }

            if let prev = pendingVideoFrame {
                let dur = max(1, min(normDts - prev.dts90k, 90_000))
                lastVideoFrameDuration = dur
                emitVideoFrame(prev, duration90k: dur)
            }

            lastNormalizedVideoDts = normDts
            pendingVideoFrame = PendingVideoFrame(
                avccData: avccPayload,
                formatDescription: formatDesc,
                pts90k: normPts,
                dts90k: normDts,
                isKeyframe: isKeyframe
            )
        }

        private func emitVideoFrame(_ frame: PendingVideoFrame, duration90k: Int64) {
            guard let callback = onVideoSample else { return }
            let timing = CMSampleTimingInfo(
                duration: CMTime(value: duration90k, timescale: 90_000),
                presentationTimeStamp: CMTime(value: frame.pts90k, timescale: 90_000),
                decodeTimeStamp: CMTime(value: frame.dts90k, timescale: 90_000)
            )
            if let sb = OfflineMediaRemuxer.makeSampleBuffer(
                data: frame.avccData,
                formatDescription: frame.formatDescription,
                timing: timing,
                isSync: frame.isKeyframe
            ) {
                let dtsSec = Double(frame.dts90k) / 90_000.0
                lastEmittedVideoSec = max(lastEmittedVideoSec, dtsSec)
                callback(sb, dtsSec)
            }
        }

        private func processAudioPes(_ pes: Data) {
            guard let header = parsePesHeader(pes) else { return }
            let payload = pes.subdata(in: header.payloadOffset..<pes.count)
            guard !payload.isEmpty else { return }

            if let rawPts = header.pts90k {
                if firstAudioPts90k == nil {
                    firstAudioPts90k = rawPts
                }
                if let prevRaw = lastRawAudioPts {
                    let delta = rawPts - prevRaw
                    let wrapThreshold: Int64 = 1 << 32
                    if delta < -wrapThreshold {
                        audioDiscontinuityOffset += (1 << 33)
                    } else if delta < -90_000 || delta > 90_000 * 10 {
                        let expectedNext = (nextAudioPts90k ?? (prevRaw + audioDiscontinuityOffset - audioBasePts90k)) + audioBasePts90k
                        audioDiscontinuityOffset = expectedNext - rawPts
                    }
                }
                lastRawAudioPts = rawPts

                let normPts = max(0, (rawPts + audioDiscontinuityOffset) - audioBasePts90k)
                if let curNext = nextAudioPts90k {
                    // Resync to PES PTS only if drift exceeds 45ms; otherwise stay sample-contiguous
                    if abs(normPts - curNext) > 4_050 {
                        nextAudioPts90k = max(curNext, normPts)
                    }
                } else {
                    nextAudioPts90k = normPts
                }
            }

            if audioAdtsCarry.isEmpty {
                audioAdtsCarry = payload
            } else {
                audioAdtsCarry.append(payload)
            }

            var pos = 0
            let total = audioAdtsCarry.count
            while pos + 7 <= total {
                if audioAdtsCarry[pos] != 0xFF || (audioAdtsCarry[pos + 1] & 0xF0) != 0xF0 {
                    pos += 1
                    continue
                }
                let protectionAbsent = (audioAdtsCarry[pos + 1] & 0x01) != 0
                let headerLen = protectionAbsent ? 7 : 9
                let profileObjType = Int((audioAdtsCarry[pos + 2] >> 6) & 0x03) + 1
                let srIdx = Int((audioAdtsCarry[pos + 2] >> 2) & 0x0F)
                let rawCh = Int(((audioAdtsCarry[pos + 2] & 0x01) << 2) | ((audioAdtsCarry[pos + 3] >> 6) & 0x03))
                let frameLen = (Int(audioAdtsCarry[pos + 3] & 0x03) << 11)
                    | (Int(audioAdtsCarry[pos + 4]) << 3)
                    | Int((audioAdtsCarry[pos + 5] >> 5) & 0x07)

                guard srIdx < Self.adtsSampleRates.count,
                      frameLen >= headerLen,
                      frameLen <= 8192 else {
                    pos += 1
                    continue
                }
                if pos + frameLen > total {
                    // Incomplete ADTS frame spans into next PES packet
                    break
                }

                let sr = Self.adtsSampleRates[srIdx]
                let channels = (rawCh == 7) ? 8 : max(1, rawCh)

                if audioFormatDescription == nil || sr != audioSampleRate || channels != audioChannels || profileObjType != audioProfileObjType {
                    audioSampleRate = sr
                    audioChannels = channels
                    audioProfileObjType = profileObjType
                    audioSrIndex = srIdx
                    audioFormatDescription = OfflineMediaRemuxer.makeAacFormatDescription(
                        profileObjectType: profileObjType,
                        samplingFreqIndex: srIdx,
                        sampleRate: Double(sr),
                        channelConfig: rawCh == 0 ? 2 : rawCh,
                        channels: UInt32(channels)
                    )
                }

                let aacRaw = audioAdtsCarry.subdata(in: (pos + headerLen)..<(pos + frameLen))
                let frameDuration90k = Int64((1024.0 * 90_000.0 / Double(sr)).rounded())
                let pts90k = nextAudioPts90k ?? 0
                nextAudioPts90k = pts90k + frameDuration90k

                if let callback = onAudioSample, let aFmt = audioFormatDescription, !aacRaw.isEmpty {
                    let timing = CMSampleTimingInfo(
                        duration: CMTime(value: 1024, timescale: CMTimeScale(sr)),
                        presentationTimeStamp: CMTime(value: pts90k, timescale: 90_000),
                        decodeTimeStamp: .invalid
                    )
                    if let sb = OfflineMediaRemuxer.makeSampleBuffer(
                        data: aacRaw,
                        formatDescription: aFmt,
                        timing: timing,
                        isSync: true
                    ) {
                        let ptsSec = Double(pts90k) / 90_000.0
                        lastEmittedAudioSec = max(lastEmittedAudioSec, ptsSec)
                        callback(sb, ptsSec)
                    }
                }

                pos += frameLen
            }

            if pos > 0 {
                if pos >= audioAdtsCarry.count {
                    audioAdtsCarry.removeAll(keepingCapacity: true)
                } else {
                    audioAdtsCarry = Data(audioAdtsCarry[pos...])
                }
            }
        }

        private func splitAnnexBNalus(_ data: Data) -> [Data] {
            var nalus: [Data] = []
            let count = data.count
            var i = 0
            var naluStart: Int? = nil

            while i < count {
                var startCodeLen = 0
                if i + 3 <= count && data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x01 {
                    startCodeLen = 3
                } else if i + 4 <= count && data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x00 && data[i + 3] == 0x01 {
                    startCodeLen = 4
                }

                if startCodeLen > 0 {
                    if let start = naluStart, i > start {
                        nalus.append(data.subdata(in: start..<i))
                    }
                    naluStart = i + startCodeLen
                    i += startCodeLen
                } else {
                    i += 1
                }
            }

            if let start = naluStart, count > start {
                nalus.append(data.subdata(in: start..<count))
            }
            return nalus
        }
    }

    // MARK: - ISO BMFF / fMP4 Parser

    private struct Fmp4TrackInfo {
        let trackID: UInt32
        let timescale: UInt32
        let isVideo: Bool
        let isHevc: Bool
        let width: Int32
        let height: Int32
        let formatDescription: CMFormatDescription?
    }

    private struct Fmp4Trex {
        let trackID: UInt32
        let defaultSampleDuration: UInt32
        let defaultSampleSize: UInt32
        let defaultSampleFlags: UInt32
    }

    private struct Fmp4MoovInfo {
        let videoTrack: Fmp4TrackInfo?
        let audioTrack: Fmp4TrackInfo?
        let trexByTrackId: [UInt32: Fmp4Trex]
    }

    private struct Fmp4TrackTimeline {
        let track: Fmp4TrackInfo
        let formatDescription: CMFormatDescription
        let trex: Fmp4Trex?
        let originSeconds: Double
        var lastRawDecodeTicks: Int64 = 0
        var hasSeenFragment: Bool = false
        var lastEmittedDtsTicks: Int64 = -1
        var lastEmittedSec: Double = 0
    }

    private enum Fmp4MoovParser {
        static func parse(initData: Data) throws -> Fmp4MoovInfo {
            var moovPayload: Data? = nil
            forEachBox(in: initData) { type, payload, _ in
                if type == "moov" && moovPayload == nil {
                    moovPayload = payload
                }
            }
            guard let moovPayload else {
                throw RemuxError.invalidInput("moov box not found")
            }

            var videoTrack: Fmp4TrackInfo? = nil
            var audioTrack: Fmp4TrackInfo? = nil
            var trexByTrackId: [UInt32: Fmp4Trex] = [:]

            forEachBox(in: moovPayload) { type, payload, _ in
                if type == "trak" {
                    if let parsed = try? parseTrak(payload) {
                        if parsed.isVideo && videoTrack == nil {
                            videoTrack = parsed
                        } else if !parsed.isVideo && audioTrack == nil {
                            audioTrack = parsed
                        }
                    }
                } else if type == "mvex" {
                    forEachBox(in: payload) { subType, subPayload, _ in
                        if subType == "trex", subPayload.count >= 24 {
                            let trackID = readUInt32BE(subPayload, at: 4)
                            let defDur = readUInt32BE(subPayload, at: 12)
                            let defSize = readUInt32BE(subPayload, at: 16)
                            let defFlags = readUInt32BE(subPayload, at: 20)
                            trexByTrackId[trackID] = Fmp4Trex(
                                trackID: trackID,
                                defaultSampleDuration: defDur,
                                defaultSampleSize: defSize,
                                defaultSampleFlags: defFlags
                            )
                        }
                    }
                }
            }

            return Fmp4MoovInfo(videoTrack: videoTrack, audioTrack: audioTrack, trexByTrackId: trexByTrackId)
        }

        private static func parseTrak(_ trakPayload: Data) throws -> Fmp4TrackInfo? {
            var trackID: UInt32 = 0
            var timescale: UInt32 = 90_000
            var handlerType: String = ""
            var stsdPayload: Data? = nil

            forEachBox(in: trakPayload) { type, payload, _ in
                if type == "tkhd", payload.count >= 24 {
                    let version = payload[0]
                    if version == 1, payload.count >= 24 {
                        trackID = readUInt32BE(payload, at: 20)
                    } else if payload.count >= 16 {
                        trackID = readUInt32BE(payload, at: 12)
                    }
                } else if type == "mdia" {
                    forEachBox(in: payload) { mType, mPayload, _ in
                        if mType == "mdhd", mPayload.count >= 20 {
                            let version = mPayload[0]
                            if version == 1, mPayload.count >= 24 {
                                timescale = max(1, readUInt32BE(mPayload, at: 20))
                            } else if mPayload.count >= 16 {
                                timescale = max(1, readUInt32BE(mPayload, at: 12))
                            }
                        } else if mType == "hdlr", mPayload.count >= 12 {
                            handlerType = readFourCC(mPayload, at: 8)
                        } else if mType == "minf" {
                            forEachBox(in: mPayload) { minfType, minfPayload, _ in
                                if minfType == "stbl" {
                                    forEachBox(in: minfPayload) { stblType, stblPayload, _ in
                                        if stblType == "stsd" {
                                            stsdPayload = stblPayload
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            guard trackID > 0, let stsdPayload, stsdPayload.count >= 16 else { return nil }
            let entriesData = stsdPayload.subdata(in: 8..<stsdPayload.count)

            if handlerType == "vide" {
                var parsedVideo: Fmp4TrackInfo? = nil
                var encryptedDrm = false
                forEachBox(in: entriesData) { entryType, entryPayload, _ in
                    if entryType == "encv" {
                        encryptedDrm = true
                        return
                    }
                    guard ["avc1", "avc3", "hvc1", "hev1"].contains(entryType),
                          entryPayload.count >= 78 else { return }
                    let width = Int32(readUInt16BE(entryPayload, at: 24))
                    let height = Int32(readUInt16BE(entryPayload, at: 26))
                    let isHevc = (entryType == "hvc1" || entryType == "hev1")
                    let childBoxes = entryPayload.subdata(in: 78..<entryPayload.count)
                    var codecConfigData: Data? = nil
                    forEachBox(in: childBoxes) { cType, cPayload, _ in
                        if (!isHevc && cType == "avcC") || (isHevc && cType == "hvcC") {
                            codecConfigData = cPayload
                        }
                    }
                    var fmt: CMVideoFormatDescription? = nil
                    if let cfg = codecConfigData {
                        fmt = isHevc
                            ? makeHevcFormatDescriptionFromHvcC(cfg, width: width, height: height)
                            : makeH264FormatDescriptionFromAvcC(cfg, width: width, height: height)
                    }
                    parsedVideo = Fmp4TrackInfo(
                        trackID: trackID,
                        timescale: timescale,
                        isVideo: true,
                        isHevc: isHevc,
                        width: width,
                        height: height,
                        formatDescription: fmt
                    )
                }
                if encryptedDrm && parsedVideo == nil {
                    throw RemuxError.encryptedDrmUnsupported
                }
                return parsedVideo
            } else if handlerType == "soun" {
                var parsedAudio: Fmp4TrackInfo? = nil
                var encryptedDrm = false
                forEachBox(in: entriesData) { entryType, entryPayload, _ in
                    if entryType == "enca" {
                        encryptedDrm = true
                        return
                    }
                    guard entryType == "mp4a", entryPayload.count >= 28 else { return }
                    let version = readUInt16BE(entryPayload, at: 8)
                    let channels = Int(readUInt16BE(entryPayload, at: 16))
                    let sampleRateInt = Int(readUInt16BE(entryPayload, at: 24))
                    let headerBytes: Int
                    switch version {
                    case 1: headerBytes = 44
                    case 2: headerBytes = 64
                    default: headerBytes = 28
                    }
                    guard entryPayload.count > headerBytes else { return }
                    let childBoxes = entryPayload.subdata(in: headerBytes..<entryPayload.count)
                    var esdsFullPayload: Data? = nil
                    forEachBox(in: childBoxes) { cType, cPayload, _ in
                        if cType == "esds" {
                            esdsFullPayload = cPayload
                        } else if cType == "wave" {
                            forEachBox(in: cPayload) { wType, wPayload, _ in
                                if wType == "esds" { esdsFullPayload = wPayload }
                            }
                        }
                    }
                    let fmt = makeAudioFormatFromEsds(
                        esdsFullPayload: esdsFullPayload,
                        fallbackSampleRate: Double(sampleRateInt > 0 ? sampleRateInt : 48_000),
                        fallbackChannels: UInt32(max(1, channels))
                    )
                    parsedAudio = Fmp4TrackInfo(
                        trackID: trackID,
                        timescale: timescale,
                        isVideo: false,
                        isHevc: false,
                        width: 0,
                        height: 0,
                        formatDescription: fmt
                    )
                }
                if encryptedDrm && parsedAudio == nil {
                    throw RemuxError.encryptedDrmUnsupported
                }
                return parsedAudio
            }
            return nil
        }
    }

    private enum Fmp4FragmentReader {
        private struct ParsedSampleMeta {
            let offsetInData: Int
            let size: Int
            let duration: Int64
            let dtsTicks: Int64
            let ptsTicks: Int64
            let isSync: Bool
        }

        static func firstDecodeTimeSeconds(in segmentData: Data, trackID: UInt32, timescale: UInt32) -> Double? {
            var found: Double? = nil
            forEachBox(in: segmentData) { type, payload, _ in
                guard found == nil, type == "moof" else { return }
                forEachBox(in: payload) { subType, subPayload, _ in
                    guard found == nil, subType == "traf" else { return }
                    var trafTrackId: UInt32 = 0
                    var tfdtTicks: Int64? = nil
                    forEachBox(in: subPayload) { tType, tPayload, _ in
                        if tType == "tfhd", tPayload.count >= 8 {
                            trafTrackId = readUInt32BE(tPayload, at: 4)
                        } else if tType == "tfdt", tPayload.count >= 8 {
                            let ver = tPayload[0]
                            if ver == 1, tPayload.count >= 12 {
                                tfdtTicks = Int64(bitPattern: readUInt64BE(tPayload, at: 4))
                            } else {
                                tfdtTicks = Int64(readUInt32BE(tPayload, at: 4))
                            }
                        }
                    }
                    if trafTrackId == trackID, let tfdtTicks {
                        found = Double(tfdtTicks) / Double(max(1, timescale))
                    }
                }
            }
            return found
        }

        static func extractInBandVideoFormat(from segmentData: Data, track: Fmp4TrackInfo, trex: Fmp4Trex?) -> CMVideoFormatDescription? {
            var dummy = Fmp4TrackTimeline(
                track: track,
                formatDescription: makePlaceholderFormat() ?? unsafeDummy(),
                trex: trex,
                originSeconds: 0
            )
            // Find first sample bytes for `track.trackID` and scan 4-byte length-prefixed NALUs for SPS/PPS
            var firstSampleBytes: Data? = nil
            scanFragments(in: segmentData) { moofPayload, moofOffset, mdatPayloadOffset, mdatEnd in
                guard firstSampleBytes == nil else { return }
                let metas = parseTrafSamples(
                    moofPayload: moofPayload,
                    moofOffset: moofOffset,
                    mdatPayloadOffset: mdatPayloadOffset,
                    mdatEnd: mdatEnd,
                    targetTrackID: track.trackID,
                    trex: trex,
                    timeline: &dummy
                )
                if let first = metas.first,
                   first.offsetInData >= 0,
                   first.offsetInData + first.size <= segmentData.count {
                    firstSampleBytes = segmentData.subdata(in: first.offsetInData..<(first.offsetInData + first.size))
                }
            }
            guard let sampleData = firstSampleBytes else { return nil }

            var vps: Data? = nil
            var sps: Data? = nil
            var pps: Data? = nil
            var pos = 0
            while pos + 4 <= sampleData.count {
                let len = Int(readUInt32BE(sampleData, at: pos))
                pos += 4
                guard len > 0, pos + len <= sampleData.count else { break }
                let nalu = sampleData.subdata(in: pos..<(pos + len))
                if track.isHevc {
                    let t = (nalu[0] >> 1) & 0x3F
                    if t == 32 { vps = nalu }
                    else if t == 33 { sps = nalu }
                    else if t == 34 { pps = nalu }
                } else {
                    let t = nalu[0] & 0x1F
                    if t == 7 { sps = nalu }
                    else if t == 8 { pps = nalu }
                }
                pos += len
            }
            if track.isHevc, let vps, let sps, let pps {
                return makeHevcFormatDescription(vps: vps, sps: sps, pps: pps)
            } else if !track.isHevc, let sps, let pps {
                return makeH264FormatDescription(sps: sps, pps: pps)
            }
            return nil
        }

        private static func makePlaceholderFormat() -> CMFormatDescription? {
            var desc: CMFormatDescription?
            CMFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                mediaType: kCMMediaType_Video,
                mediaSubType: kCMVideoCodecType_H264,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            return desc
        }

        private static func unsafeDummy() -> CMFormatDescription {
            makePlaceholderFormat()!
        }

        static func extractSamples(
            from segmentData: Data,
            videoTimeline: inout Fmp4TrackTimeline,
            audioTimeline: inout Fmp4TrackTimeline?,
            emit: (QueuedSample) -> Void
        ) {
            scanFragments(in: segmentData) { moofPayload, moofOffset, mdatPayloadOffset, mdatEnd in
                let videoMetas = parseTrafSamples(
                    moofPayload: moofPayload,
                    moofOffset: moofOffset,
                    mdatPayloadOffset: mdatPayloadOffset,
                    mdatEnd: mdatEnd,
                    targetTrackID: videoTimeline.track.trackID,
                    trex: videoTimeline.trex,
                    timeline: &videoTimeline
                )
                for meta in videoMetas {
                    guard meta.offsetInData >= 0, meta.offsetInData + meta.size <= segmentData.count, meta.size > 0 else { continue }
                    let bytes = segmentData.subdata(in: meta.offsetInData..<(meta.offsetInData + meta.size))
                    let ts = CMTimeScale(max(1, videoTimeline.track.timescale))
                    let timing = CMSampleTimingInfo(
                        duration: CMTime(value: max(1, meta.duration), timescale: ts),
                        presentationTimeStamp: CMTime(value: meta.ptsTicks, timescale: ts),
                        decodeTimeStamp: CMTime(value: meta.dtsTicks, timescale: ts)
                    )
                    let isSync = meta.isSync || containsKeyframeNalu(inAvccSample: bytes, isHevc: videoTimeline.track.isHevc)
                    if let sb = OfflineMediaRemuxer.makeSampleBuffer(
                        data: bytes,
                        formatDescription: videoTimeline.formatDescription,
                        timing: timing,
                        isSync: isSync
                    ) {
                        let dtsSec = Double(meta.dtsTicks) / Double(ts)
                        videoTimeline.lastEmittedSec = max(videoTimeline.lastEmittedSec, dtsSec)
                        emit(QueuedSample(isVideo: true, dtsSeconds: dtsSec, sampleBuffer: sb))
                    }
                }

                if var aLine = audioTimeline {
                    let audioMetas = parseTrafSamples(
                        moofPayload: moofPayload,
                        moofOffset: moofOffset,
                        mdatPayloadOffset: mdatPayloadOffset,
                        mdatEnd: mdatEnd,
                        targetTrackID: aLine.track.trackID,
                        trex: aLine.trex,
                        timeline: &aLine
                    )
                    for meta in audioMetas {
                        guard meta.offsetInData >= 0, meta.offsetInData + meta.size <= segmentData.count, meta.size > 0 else { continue }
                        let bytes = segmentData.subdata(in: meta.offsetInData..<(meta.offsetInData + meta.size))
                        let ts = CMTimeScale(max(1, aLine.track.timescale))
                        let timing = CMSampleTimingInfo(
                            duration: CMTime(value: max(1, meta.duration), timescale: ts),
                            presentationTimeStamp: CMTime(value: meta.ptsTicks, timescale: ts),
                            decodeTimeStamp: .invalid
                        )
                        if let sb = OfflineMediaRemuxer.makeSampleBuffer(
                            data: bytes,
                            formatDescription: aLine.formatDescription,
                            timing: timing,
                            isSync: true
                        ) {
                            let ptsSec = Double(meta.ptsTicks) / Double(ts)
                            aLine.lastEmittedSec = max(aLine.lastEmittedSec, ptsSec)
                            emit(QueuedSample(isVideo: false, dtsSeconds: ptsSec, sampleBuffer: sb))
                        }
                    }
                    audioTimeline = aLine
                }
            }
        }

        static func extractAudioOnlySamples(
            from segmentData: Data,
            audioTimeline: inout Fmp4TrackTimeline?,
            emit: (QueuedSample) -> Void
        ) {
            guard var aLine = audioTimeline else { return }
            scanFragments(in: segmentData) { moofPayload, moofOffset, mdatPayloadOffset, mdatEnd in
                let audioMetas = parseTrafSamples(
                    moofPayload: moofPayload,
                    moofOffset: moofOffset,
                    mdatPayloadOffset: mdatPayloadOffset,
                    mdatEnd: mdatEnd,
                    targetTrackID: aLine.track.trackID,
                    trex: aLine.trex,
                    timeline: &aLine
                )
                for meta in audioMetas {
                    guard meta.offsetInData >= 0, meta.offsetInData + meta.size <= segmentData.count, meta.size > 0 else { continue }
                    let bytes = segmentData.subdata(in: meta.offsetInData..<(meta.offsetInData + meta.size))
                    let ts = CMTimeScale(max(1, aLine.track.timescale))
                    let timing = CMSampleTimingInfo(
                        duration: CMTime(value: max(1, meta.duration), timescale: ts),
                        presentationTimeStamp: CMTime(value: meta.ptsTicks, timescale: ts),
                        decodeTimeStamp: .invalid
                    )
                    if let sb = OfflineMediaRemuxer.makeSampleBuffer(
                        data: bytes,
                        formatDescription: aLine.formatDescription,
                        timing: timing,
                        isSync: true
                    ) {
                        let ptsSec = Double(meta.ptsTicks) / Double(ts)
                        aLine.lastEmittedSec = max(aLine.lastEmittedSec, ptsSec)
                        emit(QueuedSample(isVideo: false, dtsSeconds: ptsSec, sampleBuffer: sb))
                    }
                }
            }
            audioTimeline = aLine
        }

        private static func scanFragments(
            in data: Data,
            handler: (_ moofPayload: Data, _ moofOffset: Int, _ mdatPayloadOffset: Int, _ mdatEnd: Int) -> Void
        ) {
            var pendingMoof: (payload: Data, offset: Int)? = nil
            forEachBox(in: data) { type, payload, boxRange in
                if type == "moof" {
                    pendingMoof = (payload, boxRange.boxStart)
                } else if type == "mdat", let moof = pendingMoof {
                    handler(moof.payload, moof.offset, boxRange.payloadStart, boxRange.boxEnd)
                    pendingMoof = nil
                }
            }
        }

        private static func parseTrafSamples(
            moofPayload: Data,
            moofOffset: Int,
            mdatPayloadOffset: Int,
            mdatEnd: Int,
            targetTrackID: UInt32,
            trex: Fmp4Trex?,
            timeline: inout Fmp4TrackTimeline
        ) -> [ParsedSampleMeta] {
            var results: [ParsedSampleMeta] = []
            let timescale = Int64(max(1, timeline.track.timescale))
            let originTicks = Int64((timeline.originSeconds * Double(timescale)).rounded())

            forEachBox(in: moofPayload) { type, trafPayload, _ in
                guard type == "traf" else { return }

                var trackID: UInt32 = 0
                var baseDataOffset: Int64? = nil
                var defaultDuration: UInt32 = trex?.defaultSampleDuration ?? 0
                var defaultSize: UInt32 = trex?.defaultSampleSize ?? 0
                var defaultFlags: UInt32 = trex?.defaultSampleFlags ?? 0
                var defaultBaseIsMoof = false
                var tfdtTicks: Int64? = nil
                var trunPayloads: [Data] = []

                forEachBox(in: trafPayload) { subType, subPayload, _ in
                    if subType == "tfhd", subPayload.count >= 8 {
                        let flags = (UInt32(subPayload[1]) << 16) | (UInt32(subPayload[2]) << 8) | UInt32(subPayload[3])
                        trackID = readUInt32BE(subPayload, at: 4)
                        var cursor = 8
                        if (flags & 0x000001) != 0, cursor + 8 <= subPayload.count {
                            baseDataOffset = Int64(bitPattern: readUInt64BE(subPayload, at: cursor))
                            cursor += 8
                        }
                        if (flags & 0x000002) != 0, cursor + 4 <= subPayload.count {
                            cursor += 4 // sample_description_index
                        }
                        if (flags & 0x000008) != 0, cursor + 4 <= subPayload.count {
                            defaultDuration = readUInt32BE(subPayload, at: cursor)
                            cursor += 4
                        }
                        if (flags & 0x000010) != 0, cursor + 4 <= subPayload.count {
                            defaultSize = readUInt32BE(subPayload, at: cursor)
                            cursor += 4
                        }
                        if (flags & 0x000020) != 0, cursor + 4 <= subPayload.count {
                            defaultFlags = readUInt32BE(subPayload, at: cursor)
                            cursor += 4
                        }
                        defaultBaseIsMoof = (flags & 0x020000) != 0
                    } else if subType == "tfdt", subPayload.count >= 8 {
                        let ver = subPayload[0]
                        if ver == 1, subPayload.count >= 12 {
                            tfdtTicks = Int64(bitPattern: readUInt64BE(subPayload, at: 4))
                        } else {
                            tfdtTicks = Int64(readUInt32BE(subPayload, at: 4))
                        }
                    } else if subType == "trun" {
                        trunPayloads.append(subPayload)
                    }
                }

                guard trackID == targetTrackID else { return }

                var currentRawDts: Int64
                if let tfdt = tfdtTicks {
                    currentRawDts = tfdt
                } else if timeline.hasSeenFragment {
                    currentRawDts = timeline.lastRawDecodeTicks
                } else {
                    currentRawDts = originTicks
                }
                timeline.hasSeenFragment = true

                var sequentialCursor = mdatPayloadOffset

                for trun in trunPayloads {
                    guard trun.count >= 8 else { continue }
                    let version = trun[0]
                    let flags = (UInt32(trun[1]) << 16) | (UInt32(trun[2]) << 8) | UInt32(trun[3])
                    let sampleCount = Int(readUInt32BE(trun, at: 4))
                    var cursor = 8

                    var dataOffset: Int32? = nil
                    if (flags & 0x000001) != 0, cursor + 4 <= trun.count {
                        dataOffset = Int32(bitPattern: readUInt32BE(trun, at: cursor))
                        cursor += 4
                    }
                    var firstSampleFlags: UInt32? = nil
                    if (flags & 0x000004) != 0, cursor + 4 <= trun.count {
                        firstSampleFlags = readUInt32BE(trun, at: cursor)
                        cursor += 4
                    }

                    // Resolve starting byte offset inside the current fragment buffer cleanly
                    var dataPos = sequentialCursor
                    if let dOff = dataOffset {
                        let moofRelative = moofOffset + Int(dOff)
                        if (defaultBaseIsMoof || baseDataOffset == nil),
                           moofRelative >= mdatPayloadOffset && moofRelative < mdatEnd {
                            dataPos = moofRelative
                        } else if let bOff = baseDataOffset {
                            let baseRelative = Int(bOff) + Int(dOff)
                            if baseRelative >= mdatPayloadOffset && baseRelative < mdatEnd {
                                dataPos = baseRelative
                            } else if moofRelative >= mdatPayloadOffset && moofRelative < mdatEnd {
                                dataPos = moofRelative
                            }
                        }
                    }

                    for idx in 0..<sampleCount {
                        var sampleDur = Int64(defaultDuration)
                        var sampleSize = Int(defaultSize)
                        var sampleFlags = (idx == 0 ? (firstSampleFlags ?? defaultFlags) : defaultFlags)
                        var cto: Int64 = 0

                        if (flags & 0x000100) != 0 {
                            guard cursor + 4 <= trun.count else { break }
                            sampleDur = Int64(readUInt32BE(trun, at: cursor))
                            cursor += 4
                        }
                        if (flags & 0x000200) != 0 {
                            guard cursor + 4 <= trun.count else { break }
                            sampleSize = Int(readUInt32BE(trun, at: cursor))
                            cursor += 4
                        }
                        if (flags & 0x000400) != 0 {
                            guard cursor + 4 <= trun.count else { break }
                            sampleFlags = readUInt32BE(trun, at: cursor)
                            cursor += 4
                        }
                        if (flags & 0x000800) != 0 {
                            guard cursor + 4 <= trun.count else { break }
                            let rawCto = readUInt32BE(trun, at: cursor)
                            cto = (version == 1) ? Int64(Int32(bitPattern: rawCto)) : Int64(rawCto)
                            cursor += 4
                        }

                        var normDts = currentRawDts - originTicks
                        var normPts = normDts + cto
                        if normDts < 0 {
                            let shift = -normDts
                            normDts += shift
                            normPts += shift
                        }
                        if timeline.track.isVideo && normDts <= timeline.lastEmittedDtsTicks {
                            let nudge = (timeline.lastEmittedDtsTicks + 1) - normDts
                            normDts += nudge
                            normPts += nudge
                        }
                        if normPts < 0 { normPts = 0 }
                        timeline.lastEmittedDtsTicks = normDts

                        let isSync = (sampleFlags & 0x0001_0000) == 0

                        if sampleSize > 0 && dataPos >= mdatPayloadOffset && dataPos + sampleSize <= mdatEnd {
                            results.append(ParsedSampleMeta(
                                offsetInData: dataPos,
                                size: sampleSize,
                                duration: max(1, sampleDur),
                                dtsTicks: normDts,
                                ptsTicks: normPts,
                                isSync: isSync
                            ))
                        }

                        dataPos += sampleSize
                        sequentialCursor = max(sequentialCursor, dataPos)
                        currentRawDts += max(1, sampleDur)
                    }
                }

                timeline.lastRawDecodeTicks = currentRawDts
            }

            return results
        }

        private static func containsKeyframeNalu(inAvccSample data: Data, isHevc: Bool) -> Bool {
            var pos = 0
            while pos + 4 <= data.count {
                let len = Int(readUInt32BE(data, at: pos))
                pos += 4
                guard len > 0, pos + len <= data.count else { break }
                if isHevc {
                    let t = (data[pos] >> 1) & 0x3F
                    if t == 19 || t == 20 || t == 21 { return true }
                } else {
                    let t = data[pos] & 0x1F
                    if t == 5 { return true }
                }
                pos += len
            }
            return false
        }
    }

    // MARK: - CoreMedia Format Description & SampleBuffer Factories

    static func makeSampleBuffer(
        data: Data,
        formatDescription: CMFormatDescription,
        timing: CMSampleTimingInfo,
        isSync: Bool
    ) -> CMSampleBuffer? {
        guard !data.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleTiming = timing
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &sampleTiming,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isSync ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    static func makeH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        guard !sps.isEmpty, !pps.isEmpty else { return nil }
        return sps.withUnsafeBytes { spsRaw -> CMVideoFormatDescription? in
            pps.withUnsafeBytes { ppsRaw -> CMVideoFormatDescription? in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return nil
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                var desc: CMVideoFormatDescription?
                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
                return status == noErr ? desc : nil
            }
        }
    }

    static func makeHevcFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { return nil }
        return vps.withUnsafeBytes { vpsRaw -> CMVideoFormatDescription? in
            sps.withUnsafeBytes { spsRaw -> CMVideoFormatDescription? in
                pps.withUnsafeBytes { ppsRaw -> CMVideoFormatDescription? in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return nil
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    var desc: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                    return status == noErr ? desc : nil
                }
            }
        }
    }

    private static func makeH264FormatDescriptionFromAvcC(_ avcC: Data, width: Int32, height: Int32) -> CMVideoFormatDescription? {
        // First parse SPS/PPS directly if present so dimensions & metadata are derived natively by CoreMedia
        if avcC.count >= 7 {
            let numSps = Int(avcC[5] & 0x1F)
            var cursor = 6
            var firstSps: Data? = nil
            var firstPps: Data? = nil
            for _ in 0..<numSps {
                guard cursor + 2 <= avcC.count else { break }
                let len = Int(readUInt16BE(avcC, at: cursor))
                cursor += 2
                guard cursor + len <= avcC.count else { break }
                if firstSps == nil { firstSps = avcC.subdata(in: cursor..<(cursor + len)) }
                cursor += len
            }
            if cursor < avcC.count {
                let numPps = Int(avcC[cursor])
                cursor += 1
                for _ in 0..<numPps {
                    guard cursor + 2 <= avcC.count else { break }
                    let len = Int(readUInt16BE(avcC, at: cursor))
                    cursor += 2
                    guard cursor + len <= avcC.count else { break }
                    if firstPps == nil { firstPps = avcC.subdata(in: cursor..<(cursor + len)) }
                    cursor += len
                }
            }
            if let sps = firstSps, let pps = firstPps,
               let desc = makeH264FormatDescription(sps: sps, pps: pps) {
                return desc
            }
        }

        // Fallback: build via avcC sample description extension atom
        guard width > 0, height > 0 else { return nil }
        let extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: [
                "avcC": avcC as NSData
            ]
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        return status == noErr ? desc : nil
    }

    private static func makeHevcFormatDescriptionFromHvcC(_ hvcC: Data, width: Int32, height: Int32) -> CMVideoFormatDescription? {
        guard width > 0, height > 0, !hvcC.isEmpty else { return nil }
        let extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: [
                "hvcC": hvcC as NSData
            ]
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        return status == noErr ? desc : nil
    }

    static func makeAacFormatDescription(
        profileObjectType: Int,
        samplingFreqIndex: Int,
        sampleRate: Double,
        channelConfig: Int,
        channels: UInt32
    ) -> CMAudioFormatDescription? {
        let asc0 = UInt8(((profileObjectType & 0x1F) << 3) | ((samplingFreqIndex & 0x0E) >> 1))
        let asc1 = UInt8(((samplingFreqIndex & 0x01) << 7) | ((channelConfig & 0x0F) << 3))
        let asc = Data([asc0, asc1])
        let esds = makeEsdsMagicCookie(audioSpecificConfig: asc)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(profileObjectType),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var desc: CMAudioFormatDescription?
        let status = esds.withUnsafeBytes { cookiePtr in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: esds.count,
                magicCookie: cookiePtr.baseAddress,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        return status == noErr ? desc : nil
    }

    private static func makeAudioFormatFromEsds(
        esdsFullPayload: Data?,
        fallbackSampleRate: Double,
        fallbackChannels: UInt32
    ) -> CMAudioFormatDescription? {
        let sampleRates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        var sampleRate = fallbackSampleRate
        var channels = fallbackChannels
        var formatFlags: UInt32 = 2
        var magicCookie: Data? = nil

        if let esdsFullPayload, esdsFullPayload.count > 4 {
            let esDescriptor = esdsFullPayload.subdata(in: 4..<esdsFullPayload.count)
            magicCookie = esDescriptor
            if let asc = extractAudioSpecificConfig(fromEsDescriptor: esDescriptor), asc.count >= 2 {
                let objType = Int((asc[0] >> 3) & 0x1F)
                let srIdx = Int(((asc[0] & 0x07) << 1) | ((asc[1] >> 7) & 0x01))
                let chCfg = Int((asc[1] >> 3) & 0x0F)
                if objType > 0 { formatFlags = UInt32(objType) }
                if srIdx < sampleRates.count { sampleRate = Double(sampleRates[srIdx]) }
                if chCfg > 0 { channels = UInt32(chCfg == 7 ? 8 : chCfg) }
                // Rebuild clean compact ES_Descriptor so AVAssetWriter always accepts it cleanly
                magicCookie = makeEsdsMagicCookie(audioSpecificConfig: asc)
            }
        }

        if magicCookie == nil {
            let srIdx = sampleRates.firstIndex(of: Int(sampleRate.rounded())) ?? 3
            let chCfg = channels == 8 ? 7 : Int(min(6, max(1, channels)))
            return makeAacFormatDescription(
                profileObjectType: Int(formatFlags),
                samplingFreqIndex: srIdx,
                sampleRate: sampleRate,
                channelConfig: chCfg,
                channels: channels
            )
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: formatFlags,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var desc: CMAudioFormatDescription?
        let cookie = magicCookie!
        let status = cookie.withUnsafeBytes { ptr in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: cookie.count,
                magicCookie: ptr.baseAddress,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        return status == noErr ? desc : nil
    }

    static func makeEsdsMagicCookie(audioSpecificConfig asc: Data) -> Data {
        var dsi = Data([0x05, UInt8(asc.count)])
        dsi.append(asc)

        var dcdPayload = Data([
            0x40, 0x15,
            0x00, 0x00, 0x00,
            0x00, 0x01, 0xF4, 0x00,
            0x00, 0x01, 0xF4, 0x00
        ])
        dcdPayload.append(dsi)
        var dcd = Data([0x04, UInt8(dcdPayload.count)])
        dcd.append(dcdPayload)

        let sl = Data([0x06, 0x01, 0x02])

        var esPayload = Data([0x00, 0x00, 0x00])
        esPayload.append(dcd)
        esPayload.append(sl)
        var es = Data([0x03, UInt8(esPayload.count)])
        es.append(esPayload)
        return es
    }

    private static func extractAudioSpecificConfig(fromEsDescriptor data: Data) -> Data? {
        func readLength(_ bytes: Data, cursor: inout Int) -> Int? {
            var length = 0
            for _ in 0..<4 {
                guard cursor < bytes.count else { return nil }
                let b = Int(bytes[cursor])
                cursor += 1
                length = (length << 7) | (b & 0x7F)
                if (b & 0x80) == 0 {
                    return length
                }
            }
            return length
        }

        var cursor = 0
        while cursor < data.count {
            let tag = data[cursor]
            cursor += 1
            guard let len = readLength(data, cursor: &cursor), cursor + len <= data.count else { break }
            let end = cursor + len

            if tag == 0x03 {
                // ES_Descriptor: skip ES_ID (2) + flags (1) + optional fields
                guard cursor + 3 <= end else { break }
                let flags = data[cursor + 2]
                cursor += 3
                if (flags & 0x80) != 0 { cursor += 2 } // streamDependenceFlag
                if (flags & 0x40) != 0, cursor < end {
                    let urlLen = Int(data[cursor])
                    cursor += 1 + urlLen
                }
                if (flags & 0x20) != 0 { cursor += 2 } // OCRstreamFlag
                continue
            } else if tag == 0x04 {
                // DecoderConfigDescriptor: skip fixed 13 bytes
                guard cursor + 13 <= end else { break }
                cursor += 13
                continue
            } else if tag == 0x05 {
                return data.subdata(in: cursor..<end)
            } else {
                cursor = end
            }
        }
        return nil
    }

    // MARK: - Low-Level ISO BMFF Box Iteration

    private struct BoxRange {
        let boxStart: Int
        let payloadStart: Int
        let boxEnd: Int
    }

    private static func forEachBox(in data: Data, body: (_ type: String, _ payload: Data, _ range: BoxRange) -> Void) {
        var offset = 0
        let total = data.count
        while offset + 8 <= total {
            let size32 = readUInt32BE(data, at: offset)
            let boxType = readFourCC(data, at: offset + 4)
            let boxSize: Int
            let headerSize: Int
            if size32 == 1 {
                guard offset + 16 <= total else { break }
                let size64 = readUInt64BE(data, at: offset + 8)
                guard size64 >= 16, size64 <= UInt64(total - offset) else { break }
                boxSize = Int(size64)
                headerSize = 16
            } else if size32 == 0 {
                boxSize = total - offset
                headerSize = 8
            } else {
                guard size32 >= 8, Int(size32) <= total - offset else { break }
                boxSize = Int(size32)
                headerSize = 8
            }

            let payloadStart = offset + headerSize
            let boxEnd = offset + boxSize
            let payload = data.subdata(in: payloadStart..<boxEnd)
            body(boxType, payload, BoxRange(boxStart: offset, payloadStart: payloadStart, boxEnd: boxEnd))
            offset = boxEnd
        }
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: offset)) << 32) | UInt64(readUInt32BE(data, at: offset + 4))
    }

    private static func readFourCC(_ data: Data, at offset: Int) -> String {
        String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? "????"
    }
}
