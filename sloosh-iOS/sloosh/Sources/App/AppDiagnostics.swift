import Foundation
import SwiftUI

// A small, independent checkpoint survives an abrupt exit even if the
// asynchronous log queue is still busy. Never store media or account data.
enum PlayerCheckpoint: String {
    case present, load, streamResolved, activatingAudio, createItem, attachItem
    case itemAttached, observing, ready, failed, dismiss

    case launch, selected, presenting, background

    // Accept the single line written by build 2808 as well. Never copy
    // unvalidated data into the exported log.
    static func read(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url), data.count <= 4096 else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(32).compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count == 3, let time = Int(fields[0]), let build = Int(fields[1]),
                  let stage = Self(rawValue: String(fields[2])) else { return nil }
            return "\(time) \(build) \(stage.rawValue)"
        }
    }

    static func append(_ stage: Self, build: Int, to url: URL) throws {
        var lines = Array(read(url).suffix(31))
        lines.append("\(Int(Date().timeIntervalSince1970)) \(build) \(stage.rawValue)")
        try Data(lines.joined(separator: "\n").utf8).write(to: url, options: .atomic)
    }
}

/// Глобальная система скрытого логирования и отлова крашей.
class AppDiagnostics: ObservableObject {
    static let shared = AppDiagnostics()
    
    @Published var hasCrashLog = false
    
    private let checkpointURL = URL.applicationSupportDirectory.appendingPathComponent("player-stage.txt")
    private let checkpointLock = NSLock()

    func recordPlayerStage(_ stage: PlayerCheckpoint) {
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        do {
            try checkpointLock.withLock {
                try PlayerCheckpoint.append(stage, build: build, to: checkpointURL)
            }
        } catch {
            log("[PlayerCheckpoint] write failed code=\((error as NSError).code)")
        }
        log("[PlayerCheckpoint] build=\(build) stage=\(stage.rawValue)")
    }

    private let logsFileURL: URL
    private let crashFileURL: URL
    private let ioQueue = DispatchQueue(label: "ru.sloosh.appdiagnostics.io", qos: .utility)
    /// Accessed exclusively on `ioQueue` (ISO8601DateFormatter is not thread-safe).
    private let ioDateFormatter = ISO8601DateFormatter()
    
    private init() {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let docDir = paths[0]
        
        logsFileURL = docDir.appendingPathComponent("sloosh_logs.txt")
        crashFileURL = docDir.appendingPathComponent("sloosh_crash.txt")
        
        // An abrupt termination does not always reach the Obj-C exception handler.
        // Keep only recent playback state transitions for one subsequent launch.
        let interrupted = UserDefaults.standard.bool(forKey: "sloosh_is_running")
        let tail = interrupted ? Self.previousPlaybackEvents(in: logsFileURL) : []
        let fm = FileManager.default
        try? fm.createDirectory(at: checkpointURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = URL.cachesDirectory.appendingPathComponent("player-stage.txt")
        if !fm.fileExists(atPath: checkpointURL.path), fm.fileExists(atPath: legacy.path) {
            try? fm.moveItem(at: legacy, to: checkpointURL)
        }
        let previous = PlayerCheckpoint.read(checkpointURL)
        try? FileManager.default.removeItem(at: logsFileURL)
        
        checkPreviousCrash()
        
        if !tail.isEmpty {
            log("=== Previous foreground session ended without a background event ===")
            for event in tail { log("[Previous session] " + event) }
        }
        for entry in previous { log("[PlayerCheckpoint] history (unix build stage): " + entry) }
        log("=== NEW SESSION STARTED ===")
        recordPlayerStage(.launch)
    }
    
    private static func previousPlaybackEvents(in file: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return [] }
        try? handle.seek(toOffset: end > 32768 ? end - 32768 : 0)
        guard let data = try? handle.read(upToCount: 32768) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { $0.contains(" -> [ClipPlayback] ") && !$0.contains("[Previous session]") && !$0.contains("://") }
            .suffix(12).map { String($0.prefix(320)) }
    }

    /// Записывает сообщение в скрытый файл логов.
    func log(_ message: String, file: String = #file, function: String = #function, line: Int = #line) {
        let fileName = (file as NSString).lastPathComponent
        let now = Date()

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let timestamp = self.ioDateFormatter.string(from: now)
            let logMessage = "[\(timestamp)] [\(fileName):\(line)] \(function) -> \(message)\n"

            #if DEBUG
            print(logMessage, terminator: "")
            #endif

            guard let data = logMessage.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: self.logsFileURL.path) {
                // Prevent single session log file from exceeding 2MB
                if let attrs = try? FileManager.default.attributesOfItem(atPath: self.logsFileURL.path),
                   let size = attrs[.size] as? Int64, size > 2_000_000 {
                    if let existingContent = try? String(contentsOf: self.logsFileURL, encoding: .utf8) {
                        let lines = existingContent.components(separatedBy: .newlines)
                        let trimmed = lines.suffix(1000).joined(separator: "\n")
                        try? trimmed.write(to: self.logsFileURL, atomically: true, encoding: .utf8)
                    }
                }
                
                if let fileHandle = try? FileHandle(forWritingTo: self.logsFileURL) {
                    _ = try? fileHandle.seekToEnd()
                    try? fileHandle.write(contentsOf: data)
                    try? fileHandle.close()
                }
            } else {
                try? data.write(to: self.logsFileURL, options: .atomic)
            }
        }
    }
    
    /// Запускает отлов критических ошибок (крашей).
    func startCrashMonitoring() {
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let crashMessage = """
            --- CRASH REPORT ---
            Time: \(timestamp)
            Name: \(exception.name.rawValue)
            Reason: \(exception.reason ?? "Unknown")
            
            Stack Trace:
            \(stack)
            --------------------
            """
            
            let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            let crashURL = paths[0].appendingPathComponent("sloosh_crash.txt")
            try? crashMessage.write(to: crashURL, atomically: true, encoding: .utf8)
        }
    }
    
    private func checkPreviousCrash() {
        if FileManager.default.fileExists(atPath: crashFileURL.path) {
            // Caught by NSSetUncaughtExceptionHandler or signal handler
            hasCrashLog = true
        }
    }
    
    func markRunning() {
        UserDefaults.standard.set(true, forKey: "sloosh_is_running")
    }
    
    func markGracefulExit() {
        recordPlayerStage(.background)
        UserDefaults.standard.set(false, forKey: "sloosh_is_running")
    }
    
    /// Получить URL файла с логами для отправки
    func getLogsURL() -> URL {
        ioQueue.sync { logsFileURL }
    }
    
    /// Получить URL файла краша для отправки
    func getCrashURL() -> URL {
        return crashFileURL
    }
    
    /// Очистить файл краша после отправки или отмены
    func clearCrashLog() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? FileManager.default.removeItem(at: self.crashFileURL)
            DispatchQueue.main.async {
                self.hasCrashLog = false
            }
        }
    }
    
    /// Получить последние строки логов для админ-панели
    public var recentLogs: [String] {
        ioQueue.sync {
            var result: [String] = []

            if FileManager.default.fileExists(atPath: crashFileURL.path),
               let crashContent = try? String(contentsOf: crashFileURL, encoding: .utf8) {
                let lines = crashContent.components(separatedBy: .newlines).filter { !$0.isEmpty }
                result.append(contentsOf: lines.prefix(15))
            }

            if FileManager.default.fileExists(atPath: logsFileURL.path),
               let logsContent = try? String(contentsOf: logsFileURL, encoding: .utf8) {
                let lines = logsContent.components(separatedBy: .newlines).filter { !$0.isEmpty }
                result.append(contentsOf: lines.suffix(30).reversed())
            }

            return result
        }
    }

    /// Очистить обычные логи (если разрослись)
    func clearNormalLogs() {
        checkpointLock.withLock { try? FileManager.default.removeItem(at: checkpointURL) }
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? FileManager.default.removeItem(at: self.logsFileURL)
        }
    }

    /// Очистить все логи (краши и диагностику)
    public func clearLogs() {
        clearCrashLog()
        clearNormalLogs()
    }
}
