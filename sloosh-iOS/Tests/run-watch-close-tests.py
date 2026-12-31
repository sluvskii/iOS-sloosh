"""Verify actual Watch Party closure policy, old Codable room and route wiring."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources/Data"
repo = (src / "Repositories/WatchPartyRepository.swift").read_text()
leave = repo[repo.index("    public func leaveSession(reason:"):repo.index("    private func finishLocalSession(")]
ws = repo[repo.index("        rt.watchPartyClosedPublisher"):repo.index("        rt.watchPartyNotFoundPublisher")]
assert "WatchPartyClosePolicy.canClose" in leave and "if closeParty" in leave
assert "WatchPartyClosePolicy.close" in leave and 'httpMethod = "PATCH"' not in leave
assert "finishLocalSession(partyId: closedPartyId, closeParty: false)" in ws and "leaveSession()" not in ws
with TemporaryDirectory() as tmp:
    exe = Path(tmp) / "watch-close-tests"
    run(["swiftc", "-parse-as-library", str(src / "Models/WatchPartyModels.swift"),
         str(src / "Repositories/WatchPartyClosePolicy.swift"),
         str(tests / "WatchPartyCloseTests.swift"), "-o", str(exe)], check=True)
    run([str(exe)], check=True)
