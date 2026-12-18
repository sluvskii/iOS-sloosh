import Foundation

@main
struct PersonProfileTests {
    static func main() {
        var count = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            count += 1
        }
        let portrait = "https://images.example.com/w500/a.jpg"
        let original = "https://images.example.com/original/a.jpg"
        let next = "https://images.example.com/original/b.jpg"
        check(PersonProfilePolicy.gallery(primary: portrait, photos: [next, original, portrait, next]) == [original, next],
              "Original replaces preview in place, without shifting gallery indices")
        check(PersonProfilePolicy.gallery(primary: nil, photos: ["", " ", "bad", " \(next) "]) == [next], "First valid gallery photo")
        check(PersonProfilePolicy.gallery(primary: portrait, photos: []) == [portrait], "Single portrait remains accessible")
        check(PersonProfilePolicy.role("Acting", gender: 1) == "Актриса", "Localize acting")
        check(PersonProfilePolicy.role("Режиссёр", gender: nil) == "Режиссёр", "Keep localized job")
        check(PersonProfilePolicy.role("Unknown", gender: nil) == nil, "No raw provider labels")
        check(PersonProfilePolicy.date("1965-04-04") == "4 апреля 1965", "Historical date without present age")
        let today = ISO8601DateFormatter().date(from: "2026-04-04T12:00:00Z")!
        check(PersonProfilePolicy.date("1965-04-04", ageAt: today) == "4 апреля 1965 (61 год)", "Age on birthday")
        check(PersonProfilePolicy.date("2013-04-05", ageAt: today)?.hasSuffix("(12 лет)") == true, "Russian age suffix")
        check(PersonProfilePolicy.date("2020") == "2020", "Preserve year-only dates")
        let bio = PersonBiography(text: "Текст.\nГлавные награды: A\nГлавные проекты: B: C\nИнтересный факт: D",
                                  awards: "Награда", projects: nil, fact: " ")
        check(bio.bio == "Текст." && bio.awards == "Награда", "Structured fields win without duplicated prose")
        check(bio.projects == "B: C" && bio.fact == "D", "Keep punctuation and legacy fields")
        check(PersonBiography(text: nil, awards: nil, projects: nil, fact: "Факт").fact == "Факт", "Metadata without bio")
        check(PersonSection.available(works: false, about: true) == [.about], "Only biography")
        check(PersonSection.available(works: true, about: false) == [.works], "Only works")
        check(PersonSection.available(works: false, about: false) == [.works], "Safe empty state")
        check(PersonSection.available(works: true, about: true) == [.works, .about], "Filmography first")
        for count in [1, 8, 9, 15, 50] {
            check((0..<count).allSatisfy { index in
                let start = PersonProfilePolicy.indicatorStart(index: index, count: count)
                let end = start + min(8, count)
                return start >= 0 && end <= count && (start..<end).contains(index)
            }, "Current portrait stays inside indicator window")
        }
        let years = [2024, 2019, nil, 2024]
        let scores = [8.2, 8.2, 6, 9.1]
        func order(_ mode: PersonOrder) -> [Int] {
            mode.sorted([0, 1, 2, 3], year: { years[$0] }, rating: { scores[$0] })
        }
        check(order(.popular) == [0,1,2,3], "Default server order")
        check(order(.recent) == [0,3,1,2], "Unknown dates last and stable ties")
        check(order(.oldest) == [1,0,3,2], "Early work first")
        check(order(.rating) == [3,0,1,2], "Highest rating first")
        print("Person profile: \(count) checks passed")
    }
}
