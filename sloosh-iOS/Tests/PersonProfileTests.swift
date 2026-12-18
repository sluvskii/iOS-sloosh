import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main
struct PersonProfileTests {
    static func main() {
        var count = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            count += 1
        }
        let narrow = PersonHeaderLayout.edgeFraction(imageLength: 300, viewportLength: 300)
        let normal = PersonHeaderLayout.edgeFraction(imageLength: 300, viewportLength: 390)
        let wide = PersonHeaderLayout.edgeFraction(imageLength: 300, viewportLength: 1024)
        check(narrow > 0 && narrow < normal, "Full-width slides retain a soft boundary")
        check(normal > 0.14 && normal <= wide && wide <= 0.22, "Wider margins soften without blurring the center")
        check(PersonHeaderLayout.edgeFraction(imageLength: 0, viewportLength: 390) == 0, "Empty image is safe")
        let phone = PersonHeaderLayout(width: 390, viewportHeight: 844, hasPhotos: true)
        check(abs(phone.captionTop - 358.8) < 0.1, "Caption starts in the fade on a standard phone")
        check(PersonHeaderLayout(width: 390, viewportHeight: 844, hasPhotos: false).captionTop < phone.captionTop,
              "Missing portraits use less space")
        for screen in [CGSize(width: 320, height: 568), CGSize(width: 430, height: 932),
                       CGSize(width: 844, height: 390), CGSize(width: 1024, height: 1366)] {
            let header = PersonHeaderLayout(width: screen.width, viewportHeight: screen.height, hasPhotos: true)
            check(header.captionTop <= screen.height / 2, "Room for the filmography below the caption")
            let bounds = CGSize(width: screen.width, height: header.imageHeight)
            for image in [CGSize(width: 500, height: 750), CGSize(width: 900, height: 900),
                          CGSize(width: 1200, height: 675)] {
                let fit = PersonHeaderLayout.fittedImage(image, in: bounds)
                check(fit.width <= bounds.width + 0.01 && fit.height <= bounds.height + 0.01
                      && (abs(fit.width - bounds.width) < 0.01 || abs(fit.height - bounds.height) < 0.01)
                      && abs(fit.width / fit.height - image.width / image.height) < 0.001,
                      "Largest undistorted fit without cropping")
            }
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
