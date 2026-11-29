import Foundation

public struct PlaybackSubtitle: Codable, Hashable, Equatable, Sendable {
    public let url: String
    public let label: String
    public let lang: String

    /// Короткий компактный бейдж для панели плеера ("RU", "EN", "Форс" и т.д.)
    public var shortBadge: String {
        let lowerLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerLang = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerLabel.contains("форс") || lowerLabel.contains("forced") {
            return "Форс"
        }

        if let code = Self.shortLanguageCode(from: lowerLang)
            ?? Self.shortLanguageCode(from: lowerLabel) {
            return code
        }

        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.count <= 4,
           trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
            return trimmed.uppercased()
        }
        return "Вкл"
    }

    private static func shortLanguageCode(from raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let normalized = raw.lowercased()
        let tokens = normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }

        let rules: [(keys: [String], code: String)] = [
            (["ru", "rus", "russian", "рус", "русский", "русские"], "RU"),
            (["en", "eng", "english", "англ", "английский", "английские"], "EN"),
            (["uk", "ukr", "ua", "ukrainian", "укр", "украинский", "украинские", "українська", "українські"], "UA"),
            (["fr", "fre", "fra", "french", "франц", "французский", "французские", "français"], "FR"),
            (["de", "deu", "ger", "german", "deutsch", "немец", "немецкий", "немецкие"], "DE"),
            (["es", "spa", "esp", "spanish", "испан", "испанский", "испанские", "español"], "ES"),
            (["it", "ita", "italian", "итал", "итальянский", "итальянские", "italiano"], "IT"),
            (["kk", "kaz", "kz", "kazakh", "каз", "казахский", "казахские"], "KZ"),
            (["be", "bel", "by", "belarusian", "бел", "белорусский", "белорусские"], "BY"),
            (["pl", "pol", "polish", "польск", "польский", "польские"], "PL"),
            (["pt", "por", "portuguese", "португ", "португальский", "португальские"], "PT"),
            (["tr", "tur", "turkish", "турец", "турецкий", "турецкие"], "TR"),
            (["ja", "jpn", "jp", "japanese", "япон", "японский", "японские"], "JP"),
            (["ko", "kor", "kr", "korean", "корей", "корейский", "корейские"], "KR"),
            (["zh", "chi", "zho", "cn", "chinese", "кит", "китайский", "китайские"], "CN")
        ]

        for rule in rules where rule.keys.contains(normalized) {
            return rule.code
        }
        for rule in rules where tokens.contains(where: { rule.keys.contains($0) }) {
            return rule.code
        }
        for rule in rules where rule.keys.contains(where: { $0.count >= 4 && normalized.contains($0) }) {
            return rule.code
        }
        return nil
    }
}
