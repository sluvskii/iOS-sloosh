import Foundation
import Combine

struct PersonProfile {
    let name: String
    let alias: String?
    let role: String?
    let birthday: String?
    let deathday: String?
    let birthplace: String?
    let biography: PersonBiography
    let portrait: String?
    let photos: [String]
    let works: [MediaDto]
    let sections: [PersonSection]

    init(_ data: PersonDetailsDto, initialName: String?, initialPhoto: String?) {
        let clean = PersonProfilePolicy.clean
        let name = clean(data.name) ?? clean(initialName) ?? "Без имени"
        self.name = name
        let alias = clean(data.originalName)
        self.alias = alias?.lowercased() == name.lowercased() ? nil : alias
        role = PersonProfilePolicy.role(clean(data.department) ?? data.knownForDepartment, gender: data.gender)
        let death = PersonProfilePolicy.date(data.deathday)
        deathday = death
        let birth = PersonProfilePolicy.date(data.birthday, ageAt: death == nil ? Date() : nil)
        birthday = birth
        let place = clean(data.placeOfBirth)
        birthplace = place
        let bio = PersonBiography(text: data.biography, awards: data.awards, projects: data.keyProjects, fact: data.interestingFact)
        biography = bio
        let primary = clean(data.photo) ?? clean(initialPhoto)
        let gallery = PersonProfilePolicy.gallery(primary: primary, photos: data.photos ?? [])
        photos = gallery
        portrait = PersonProfilePolicy.gallery(primary: primary, photos: []).first ?? gallery.first
        var seen = Set<String>()
        let credits = (data.filmography ?? []).filter { !isTalkShowOrReality($0) && seen.insert($0.artworkIdentifier).inserted }
        works = credits
        let hasInfo = [birth, death, place, bio.bio, bio.awards, bio.projects, bio.fact].contains { $0 != nil }
        sections = PersonSection.available(works: !credits.isEmpty, about: hasInfo, photos: !gallery.isEmpty)
    }
}

@MainActor
final class PersonDetailViewModel: ObservableObject {
    @Published private(set) var profile: PersonProfile?
    @Published private(set) var failed = false
    private var refresh: AnyCancellable?
    private var loading = false
    private let personID: Int
    private let initialName: String?
    private let initialPhoto: String?

    init(personId: Int, initialName: String?, initialPhoto: String?) {
        self.personID = personId
        self.initialName = initialName
        self.initialPhoto = initialPhoto
        if let cached = MoviesRepository.shared.getCachedPersonDetails(id: personId) { apply(cached) }
        refresh = MoviesRepository.shared.personDidRefresh.receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self, update.id == self.personID else { return }
                self.apply(update.details)
            }
    }

    private func apply(_ data: PersonDetailsDto) {
        profile = PersonProfile(data, initialName: initialName, initialPhoto: initialPhoto)
        failed = false
    }

    func loadDetails(force: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if !force, profile != nil, MoviesRepository.shared.isPersonFresh(id: personID) { return }
        failed = false
        do {
            if let data = try await MoviesRepository.shared.getPersonDetails(id: personID, force: force) {
                apply(data)
            } else {
                failed = profile == nil
            }
        } catch {
            failed = profile == nil && !Task.isCancelled
        }
    }
}
