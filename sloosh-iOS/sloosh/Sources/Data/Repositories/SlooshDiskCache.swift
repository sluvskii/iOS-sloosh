import Foundation

/// Универсальный дисковый SWR-кэш (Stale-While-Revalidate) в `Library/Caches/<namespace>/`.
/// - Автоматически пересоздаёт директорию перед каждой записью (устойчив к очистке через `CacheManager`).
/// - Никогда не удаляет устаревшие данные при чтении: возвращает снимок с `isFresh == false`,
///   чтобы интерфейс мгновенно отображал кэш без спиннеров и лениво обновлялся в фоне.
/// - Ограничивает число файлов (LRU по дате модификации) для защиты от разрастания диска.
public final class SlooshDiskCache: @unchecked Sendable {
    public struct Snapshot<T> {
        public let value: T
        public let savedAt: Date
        public let isFresh: Bool
    }

    private struct Envelope<T: Codable>: Codable {
        let savedAt: TimeInterval
        let payload: T
    }

    public let namespace: String
    public let directoryURL: URL
    private let maxEntries: Int
    private let queue: DispatchQueue
    private var writesSincePrune: Int = 0

    public init(namespace: String, maxEntries: Int = 120, baseDirectory: URL? = nil) {
        self.namespace = namespace
        self.maxEntries = max(1, maxEntries)
        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else {
            root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        }
        self.directoryURL = root.appendingPathComponent(namespace, isDirectory: true)
        self.queue = DispatchQueue(label: "com.sloosh.diskcache.\(namespace)", qos: .utility)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    /// Синхронное чтение небольших снапшотов (для мгновенного прайминга при открытии экрана/холодном старте).
    public func loadSync<T: Codable>(_ type: T.Type, key: String, freshTTL: TimeInterval) -> Snapshot<T>? {
        queue.sync {
            readEnvelope(type, key: key, freshTTL: freshTTL)
        }
    }

    /// Асинхронное чтение вне главного потока.
    public func load<T: Codable>(_ type: T.Type, key: String, freshTTL: TimeInterval) async -> Snapshot<T>? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: readEnvelope(type, key: key, freshTTL: freshTTL))
            }
        }
    }

    /// Асинхронная атомарная запись (пересоздаёт каталог при необходимости).
    public func save<T: Codable>(_ value: T, key: String) {
        let envelope = Envelope(savedAt: Date().timeIntervalSince1970, payload: value)
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        queue.async { [self] in
            writeData(data, key: key)
        }
    }

    /// Синхронная атомарная запись (для тестов и критичных миграций).
    public func saveSync<T: Codable>(_ value: T, key: String) {
        let envelope = Envelope(savedAt: Date().timeIntervalSince1970, payload: value)
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        queue.sync {
            writeData(data, key: key)
        }
    }

    public func remove(key: String) {
        queue.async { [self] in
            let url = fileURL(for: key)
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func clearAll() {
        queue.async { [self] in
            let fm = FileManager.default
            if fm.fileExists(atPath: directoryURL.path) {
                try? fm.removeItem(at: directoryURL)
            }
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    /// Одноразовая миграция старого JSON-кэша из `UserDefaults` в `Library/Caches`.
    public func migrateFromUserDefaultsIfNeeded<T: Codable>(
        _ type: T.Type,
        key: String,
        defaultsKey: String,
        freshTTL: TimeInterval,
        defaults: UserDefaults = .standard
    ) -> Snapshot<T>? {
        if let existing = loadSync(type, key: key, freshTTL: freshTTL) {
            if defaults.object(forKey: defaultsKey) != nil {
                defaults.removeObject(forKey: defaultsKey)
            }
            return existing
        }
        guard let legacyData = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(T.self, from: legacyData) else {
            return nil
        }
        save(decoded, key: key)
        defaults.removeObject(forKey: defaultsKey)
        return Snapshot(value: decoded, savedAt: .distantPast, isFresh: false)
    }

    // MARK: - Internal

    private func readEnvelope<T: Codable>(_ type: T.Type, key: String, freshTTL: TimeInterval) -> Snapshot<T>? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let savedDate = Date(timeIntervalSince1970: envelope.savedAt)
        let age = Date().timeIntervalSince(savedDate)
        let isFresh = age >= 0 && age < freshTTL
        return Snapshot(value: envelope.payload, savedAt: savedDate, isFresh: isFresh)
    }

    private func writeData(_ data: Data, key: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        let url = fileURL(for: key)
        try? data.write(to: url, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= 12 {
            writesSincePrune = 0
            pruneIfNeeded()
        }
    }

    private func pruneIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxEntries else { return }

        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        let overflow = sorted.count - maxEntries
        for url in sorted.prefix(overflow) {
            try? fm.removeItem(at: url)
        }
    }

    private func fileURL(for key: String) -> URL {
        let safe = Self.safeFilename(for: key)
        return directoryURL.appendingPathComponent("\(safe).json", isDirectory: false)
    }

    static func safeFilename(for key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var cleaned = String(key.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        if cleaned.count > 64 {
            cleaned = String(cleaned.prefix(64))
        }
        // FNV-1a 64-bit hash prevents collisions between keys that normalize to the same prefix.
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let hex = String(hash, radix: 16, uppercase: false)
        return "\(cleaned)_\(hex)"
    }
}
