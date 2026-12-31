"""Run production repository methods on synthetic data without Firebase, UIKit or credentials."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

tests = Path(__file__).resolve().parent
src = tests.parent / "sloosh/Sources"
models = src / "Data/Models"
ui = src / "UI/Messenger"
repo = (src / "Data/Repositories/MessengerRepository.swift").read_text()
model = (models / "MessengerModels.swift").read_text()
socket = (src / "Data/Network/SlooshRealtimeClient.swift").read_text()


def section(source, start, end):
    a = source.index(start)
    return source[a:source.index(end, a)]


# Use real Codable structs. Remove only platform-specific imports and display helpers.
model = model.replace("import SwiftUI", "").replace("import UIKit", "")
for start, end in [("    public func toMovieClip()", "\n}"),
                   ("    public var isCurrentlyOnline", "    public var displayTitle"),
                   ("    public var displayAccentColor", "    public var formattedSubscriberCount")]:
    model = model.replace(section(model, start, end), "")

parts = [
    ("    private let legacyDeletedMessageIdsKey", "    private var cancellables"),
    ("    private var deletedMessageIds:", "    public let messageDeliveryPublisher"),
    ("    private var lastMonotonicTimestampMs", "    public var unreadDirectCount"),
    ("    public func isMessageDeletedLocally", "    public func clearSearchResults"),
    ("    private func confirmRealtimeDeletion", "    private func handleRealtimeChannelEvent"),
    ("    public func saveConversationsToDisk", "    public func loadConversationsFromDisk"),
    ("    public func saveChannelPostsToDisk", "    // MARK: - Local Known Users"),
    ("    private func reconcileConversations", "    func retryConversations"),
    ("    public func getOrCreateChatId", "    // MARK: - Channel Creation"),
    ("    public func parseChannelPostDict", "    // MARK: - Channel Notifications"),
]
methods = "\n".join(section(repo, start, end) for start, end in parts)
methods = methods.replace("URLSession.shared", "FakeHTTP.shared").replace("UserDefaults.standard", "testStore")
assert "URLSession" not in methods and "databaseBaseURL" not in methods
events = "\n".join(section(socket, "    public func " + name + "(", " {\n") + " {}"
                   for name in ["sendChatEvent", "sendChannelEvent"])
harness = (tests / "MessengerRepositoryFixture.swift").read_text()
harness = harness.replace("// @methods", methods).replace("// @events", events)
chat_event = section(socket, "public struct SlooshRealtimeChatEvent {", "public struct SlooshRealtimeChannelEvent {")
harness = harness.replace("// @chatEvent", chat_event)
# The live route must stop before the ordinary unconditional UI publisher.
delete_route = section(repo, '        case "delete":', '        case "reaction":')
assert 'confirmRealtimeDeletion(event' in delete_route and 'return' in delete_route
assert 'markMessageAsDeletedLocally' not in delete_route

with TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "Models.swift").write_text(model)
    (folder / "Fixture.swift").write_text(harness)
    (folder / "Policy.swift").write_text((ui / "MessengerInteractionPolicy.swift").read_text().replace("import CoreGraphics", "#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif"))
    run(["swiftc", "-parse-as-library", models / "WatchPartyModels.swift", models / "UserProfile.swift",
         ui / "MessengerReliability.swift", *folder.glob("*.swift"), "-o", folder / "test"], check=True)
    run([folder / "test"], check=True)
