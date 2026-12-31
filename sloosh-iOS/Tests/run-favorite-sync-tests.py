"""Compile the production Codable favorite and sync policy with an isolated fake transport."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
models = (src / "Data/Models/Models.swift").read_text()
repo = (src / "Data/Repositories/FavoritesRepository.swift").read_text()
cloud = (src / "Data/Repositories/CloudSyncService.swift").read_text()
# Check the actual user entry points no longer push unversioned snapshots.
for pattern in ("FavoriteSyncTransaction.run(", "journal.save(state, userId: userId)",
                "state.acknowledge(result.acknowledged)", "applyFavoriteSnapshot(state.overlay(",
                "persistIntent(FavoriteSyncChange(", "$reconnectGeneration"):
    assert pattern in repo, pattern
assert "pushRemoteFavorites" not in repo + cloud
assert "async let favoriteSync: Void" in cloud
assert repo.index("try applyFavoriteSnapshot(state.overlay(") < repo.index("try journal.save(state, userId: userId)", repo.index("try applyFavoriteSnapshot(state.overlay("))
genre = models[models.index("public struct GenreDto: Codable {"):models.index("struct ExternalIdsDto: Codable {")]
dto = models[models.index("public struct FavoriteDto: Codable, Identifiable {"):models.index("    var artworkIdentifier: String", models.index("public struct FavoriteDto: Codable, Identifiable {"))] + "}\n"
with TemporaryDirectory() as temp:
    generated = Path(temp) / "DTO.swift"
    generated.write_text("import Foundation\n" + genre + dto)
    binary = Path(temp) / "favorite-sync-tests"
    run(["swiftc", "-parse-as-library", str(generated),
         str(src / "Data/Repositories/FavoriteSyncPolicy.swift"),
         str(tests / "FavoriteSyncTests.swift"), "-o", str(binary)], check=True)
    run([str(binary)], check=True)
