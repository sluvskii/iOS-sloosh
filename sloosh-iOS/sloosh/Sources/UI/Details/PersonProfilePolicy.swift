import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Reserve space only up to the quiet end of BackdropFade. The image continues
// behind the indicator, while the caption participates in normal scroll layout.
struct PersonHeaderLayout {
    let imageHeight: CGFloat
    let captionTop: CGFloat

    init(width: CGFloat, viewportHeight: CGFloat, hasPhotos: Bool) {
        let available = max(240, min(width * 1.15, viewportHeight * 0.58))
        imageHeight = hasPhotos ? min(520, available) : min(260, available)
        captionTop = imageHeight * 0.80
    }

    // A small feather also hides the boundary between two full-width pages.
    // Leave at least the central 56% of the portrait fully sharp.
    static func edgeFraction(imageLength: CGFloat, viewportLength: CGFloat) -> CGFloat {
        guard imageLength > 0 else { return 0 }
        let margin = max(0, viewportLength - imageLength) / 2
        return min(0.22, (min(20, imageLength * 0.075) + margin) / imageLength)
    }

    static func fittedImage(_ source: CGSize, in bounds: CGSize) -> CGSize {
        guard source.width > 0, source.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / source.width, bounds.height / source.height)
        return CGSize(width: source.width * scale, height: source.height * scale)
    }
}

enum PersonSection: String, CaseIterable, Identifiable {
    case works = "Работы"
    case about = "О персоне"
    var id: Self { self }

    static func available(works: Bool, about: Bool) -> [Self] {
        let options = allCases.filter {
            switch $0 {
            case .works: return works
            case .about: return about
            }
        }
        return options.isEmpty ? [.works] : options
    }
}

enum PersonOrder: String, CaseIterable {
    case popular = "По популярности"
    case recent = "Сначала новые"
    case oldest = "Сначала ранние"
    case rating = "По рейтингу"

    func sorted<Item>(_ items: [Item], year: (Item) -> Int?, rating: (Item) -> Double) -> [Item] {
        switch self {
        case .popular: return items // Server order, including ties.
        case .recent: return items.sorted { (year($0) ?? Int.min) > (year($1) ?? Int.min) }
        case .oldest: return items.sorted { (year($0) ?? Int.max) < (year($1) ?? Int.max) }
        case .rating: return items.sorted { rating($0) > rating($1) }
        }
    }
}

enum PersonProfilePolicy {
    static func indicatorStart(index: Int, count: Int) -> Int {
        min(max(0, index - 3), max(0, count - 8))
    }

    static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    // The portrait and gallery can point at two resolutions of one photograph.
    static func gallery(primary: String?, photos: [String]) -> [String] {
        var images = [String]()
        var indices = [String: Int]()
        for raw in ([primary].compactMap { $0 } + photos) {
            guard let value = clean(raw), let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(), ["https","http"].contains(scheme), url.host != nil else { continue }
            let key = value.replacingOccurrences(of: "/w500/", with: "/original/")
            if let i = indices[key] {
                if value == key { images[i] = value }
            } else {
                indices[key] = images.count
                images.append(value)
            }
        }
        return images
    }

    static func role(_ value: String?, gender: Int?) -> String? {
        guard let value = clean(value) else { return nil }
        switch value {
        case "Acting": return gender == 1 ? "Актриса" : "Актёр"
        case "Directing": return "Режиссёр"
        case "Writing": return "Сценарист"
        case "Production": return "Продюсер"
        case "Camera": return "Оператор"
        case "Sound": return "Звук"
        case "Editing": return "Монтаж"
        case "Art": return "Художник"
        case "Costume & Make-Up": return "Костюмы и грим"
        case "Visual Effects": return "Визуальные эффекты"
        default: return value.range(of: "[А-Яа-яЁё]", options: .regularExpression) == nil ? nil : value
        }
    }

    static func date(_ raw: String?, ageAt end: Date? = nil) -> String? {
        guard let raw = clean(raw) else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy-MM-dd"
        guard let date = format.date(from: raw), format.string(from: date) == raw else { return raw }
        format.locale = Locale(identifier: "ru_RU")
        format.dateFormat = "d MMMM yyyy"
        let label = format.string(from: date)
        guard let end, end >= date else { return label }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = format.timeZone
        guard let age = calendar.dateComponents([.year], from: date, to: end).year else { return label }
        let suffix = (11...14).contains(age % 100) ? "лет" :
            (age % 10 == 1 ? "год" : (2...4).contains(age % 10) ? "года" : "лет")
        return "\(label) (\(age) \(suffix))"
    }
}

struct PersonBiography {
    let bio: String?
    let awards: String?
    let projects: String?
    let fact: String?

    init(text: String?, awards: String?, projects: String?, fact: String?) {
        // Older cached responses may contain the structured fields inside the prose.
        var paragraphs = Array(repeating: [String](), count: 4)
        var section = 0
        for line in (text ?? "").components(separatedBy: "\n") {
            let content = line.replacingOccurrences(of: #"[\x{1F300}-\x{1FAFF}\x{2600}-\x{27BF}\x{2B50}\x{FE0F}]"#, with: "", options: .regularExpression)
            let parts = content.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, let key = PersonProfilePolicy.clean(String(parts[0]))?.lowercased(),
               let index = ["главные награды": 1, "главные проекты": 2, "интересный факт": 3, "интересные факты": 3][key] {
                section = index
                paragraphs[section].append(String(parts[1]))
            } else {
                paragraphs[section].append(content)
            }
        }
        let parsed = paragraphs.map { PersonProfilePolicy.clean($0.joined(separator: "\n")) }
        self.bio = parsed[0]
        self.awards = PersonProfilePolicy.clean(awards) ?? parsed[1]
        self.projects = PersonProfilePolicy.clean(projects) ?? parsed[2]
        self.fact = PersonProfilePolicy.clean(fact) ?? parsed[3]
    }
}
