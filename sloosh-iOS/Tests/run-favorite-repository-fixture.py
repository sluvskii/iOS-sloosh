"""Compile the actual FavoritesRepository with local stand-ins for Apple frameworks.

Only OS-bound interfaces are substituted: the sync orchestration, real Codable
models, durable journal, and transaction logic are unchanged. No real network.
"""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import re

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources/Data"
models = (src / "Models/Models.swift").read_text()
schema = (src / "Models/Schema.swift").read_text()
repo = (src / "Repositories/FavoritesRepository.swift").read_text()
cloud = (src / "Repositories/CloudSyncService.swift").read_text()
genre = models[models.index("public struct GenreDto: Codable {"):models.index("struct ExternalIdsDto: Codable {")]
dto = models[models.index("public struct FavoriteDto: Codable, Identifiable {"):models.index("    var artworkIdentifier: String", models.index("public struct FavoriteDto: Codable, Identifiable {"))] + "}\n"
model = schema[schema.index("final class FavoriteModel {"):]
assert model.rstrip().endswith("}")
# FavoriteModel is the last schema declaration. Stub only the property attribute.
model = model.replace("@Attribute(.unique) ", "")
repo = repo.replace("import SwiftData\n", "").replace("import Combine\n", "").replace("public ", "")
repo = repo.replace("    private init() {", "    init() {", 1)
repo = repo.replace("FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]", "FixtureContext.root")
repo = repo.replace("URLSession.shared.data(for: request)", "FixtureTransport.shared.data(for: request)")
repo = re.sub(r"#Predicate<FavoriteModel> \{ ([^{}]*) \}", lambda m: "({ (row: FavoriteModel) in " + m[1].replace("$0", "row") + " })", repo)
actual_cloud_methods = cloud[cloud.index("    func makeFavoritesURL(userId:"):cloud.index("    /// Загружает прогресс просмотров")]
with TemporaryDirectory() as tmp:
    f = Path(tmp) / "Production.swift"
    f.write_text("import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n" + genre + dto + model + repo +
        "@MainActor final class CloudSyncService {\n"
        "static let shared = CloudSyncService()\n"
        "let databaseBaseURL = \"https://fixture.invalid/users\"\n"
        "var hasPendingFavoritesPush = false; var lastSyncDate: Date?\n"
        "func syncAllData(force: Bool = false) {}\n" + actual_cloud_methods + "\n}\n")
    binary = Path(tmp) / "favorite-repository-tests"
    run(["swiftc", "-parse-as-library", str(f), str(src / "Repositories/FavoriteSyncPolicy.swift"),
         str(tests / "FavoriteRepositoryFixture.swift"), "-o", str(binary)], check=True)
    run([str(binary)], check=True)
