"""Identity/late completion tests only. Uses the real join, SSE, polling and closure branches.
Pacing, WebSocket/Firebase, UIKit and movie playback are not simulated."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import sys
tests=Path(__file__).resolve().parent
src=(Path(sys.argv[1]) if len(sys.argv)>1 else tests.parent)/"sloosh/Sources"
source=(src/"Data/Repositories/WatchPartyRepository.swift").read_text()
def method(prefix):
    i=source.index(prefix); j=source.index("\n    }",i)+6
    return source[i:j]
new="    private func isCurrentObservation(" in source
actual=method("    public func joinSession(")+"\n"
for name in ["handleStreamPayload","pollSessionState"]+(["isCurrentObservation"] if new else []):
    actual+=method("    private func "+name+"(").replace("    private func","    func",1)+"\n"
process=method("    private func processRemoteSessionUpdate(")
# Actual closure mutation and teardown. No other playback code is needed for these identity tests.
actual+=process[:process.index("        // 2. Notify host when guest connects")].replace("    private func","    func",1)+"        lastLive = remote.id\n    }"
if "    private func finishLocalSession(" in source:
    actual += "\n" + method("    private func finishLocalSession(")

actual=actual.replace("URLSession.shared","FakeHTTP.shared")
fixture=r"""
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
struct SlooshUser { var id:String;var displayName:String?;var tag:String?;var avatarUrl:String?; var displayTitle:String { displayName ?? id } }
final class AuthRepository {
    static let shared=AuthRepository()
    var currentUser:UserProfile? = UserProfile(id:"guest",displayName:"Guest",photoURL:"fixture-avatar",isAnonymous:false)
    func ensureFreshToken(force:Bool) async -> String? { nil }
}
final class MessengerRepository { static let shared=MessengerRepository();func getOrCreateChatId(peerUserId:String)->String {"chat"} }
final class AppDiagnostics { static let shared=AppDiagnostics();func log(_ s:String){} }
@MainActor final class SlooshRealtimeClient {
    static let shared=SlooshRealtimeClient();var joined:String?
    func joinWatchPartyRoom(partyId:String,displayName:String) { joined=partyId }
    func leaveWatchPartyRoom(partyId:String,closeParty:Bool) {}
}
@MainActor final class FakeHTTP {
    static let shared=FakeHTTP()
    var replies=[String:Data](), beforeDelivery:(()->Void)?
    func data(from url:URL) async throws ->(Data,URLResponse) {
        precondition(url.host=="fixture.invalid")
        let bytes = replies[url.path]!
        let hook = beforeDelivery; beforeDelivery=nil; hook?()
        return (bytes,HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    func data(for request:URLRequest) async throws ->(Data,URLResponse) {
        precondition(request.url?.host=="fixture.invalid" && request.httpMethod=="PATCH")
        return (Data(),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
}
@MainActor final class Sut {
    let databaseBaseURL="https://fixture.invalid",authQueryParam="",currentUserName="Guest"
    var activeSession:WatchPartySession?,isHost=false,peerUser:SlooshUser?,isConnected=false
    var liveReactions=[String](),lastProcessedPlaybackUpdatedAtMs:Int64=0,lastProcessedWsPlaybackSeq=0
    var peerClockOffsetMs:Int64=0
    var smoothedDrift=0.0,currentAppliedRate=1.0,lastDriftEvaluationTime=Date.distantPast,lastRateChangeTime=Date.distantPast
    var observationGeneration:UUID?,realtimeStreamTask:Task<Void,Never>?,pollingTask:Task<Void,Never>?,scheduledPlayTask:Task<Void,Never>?
    var onSessionEnded:(()->Void)?, localLeaveIntent=0, lastLive:String?
    func startObservingSession(chatId:String,partyId:String) {}
    func showToast(_ value:String) {}
    func syncServerTime(from response:URLResponse){}
    func freshAuthQueryParam() async -> String { "" }
    func leaveSession() { localLeaveIntent+=1; activeSession=nil }
    // @methods
}
@main struct Run {
    @MainActor static func main() async throws {
        func room(_ id:String,_ status:WatchPartyStatus)->WatchPartySession {
            WatchPartySession(id:id,chatId:"chat",hostUid:"host",hostName:"Host",guestUid:"guest",mediaId:id,mediaType:"movie",title:id,playback:.init(isPlaying:false,positionSec:0),status:status)
        }
        let a=room("old",.closed), aLive=room("old",.active), b=room("new",.active)
        let h=FakeHTTP.shared
        var fail=0
        func check(_ name:String,_ ok:Bool) { print("\(ok ? "PASS":"FAIL") \(name)"); if !ok { fail+=1 } }
        for (requested,mirror,exact,expected) in [("new",b,b,"new"),("old",b,a,nil),("new",a,b,"new")] {
            let sut=Sut();h.replies=["/chats/chat/watch_party.json":try JSONEncoder().encode(mirror),"/watch_parties/"+requested+".json":try JSONEncoder().encode(exact)]
            let result=await sut.joinSession(chatId:"chat",partyId:requested)
            check("invite requested=\(requested), mirror=\(mirror.id), expected=\(expected ?? "closed"), actual=\(result?.id ?? "closed")",result?.id==expected)
        }
        let encoded=try JSONSerialization.jsonObject(with:JSONEncoder().encode(a))
        let close=String(data:try JSONSerialization.data(withJSONObject:["path":"/","data":encoded]),encoding:.utf8)!
        let null = #"{"path":"/","data":null}"#
        for mode in ["old-stream-after-room-switch","old-stream-after-same-room-rejoin","wrong-id-in-current-stream","late-poll-after-switch","matching-closed","empty-alias-live-exact","confirmed-removed","mismatched-alias-live-exact"] {
            let sut=Sut(), generation=UUID(); var ended=0
            sut.activeSession=aLive; sut.observationGeneration=generation; sut.onSessionEnded={ ended+=1 }
            h.replies=["/chats/chat/watch_party.json":try JSONEncoder().encode(a),"/watch_parties/old.json":try JSONEncoder().encode(a)]
            let old="old"; var observed=old, poll=false, payload=close; var expected:String?="old"; var expectedClosed=0
            if mode=="old-stream-after-room-switch" { sut.activeSession=b; sut.observationGeneration=UUID();expected="new" }
            if mode=="old-stream-after-same-room-rejoin" { sut.observationGeneration=UUID() }
            if mode=="wrong-id-in-current-stream" { sut.activeSession=b; observed="new";expected="new" }
            if mode=="late-poll-after-switch" { poll=true;h.beforeDelivery={sut.activeSession=b;sut.observationGeneration=UUID()};expected="new" }
            if mode=="matching-closed" { expected=nil;expectedClosed=1 }
            if mode=="empty-alias-live-exact" { payload=null;h.replies=["/chats/chat/watch_party.json":Data("null".utf8),"/watch_parties/old.json":try JSONEncoder().encode(aLive)] }
            if mode=="confirmed-removed" { payload=null;h.replies=["/chats/chat/watch_party.json":Data("null".utf8),"/watch_parties/old.json":Data("null".utf8)];expected=nil;expectedClosed=1 }
            if mode=="mismatched-alias-live-exact" { poll=true;h.replies=["/chats/chat/watch_party.json":try JSONEncoder().encode(b),"/watch_parties/old.json":try JSONEncoder().encode(aLive)] }
            if poll { await sut.pollSessionState(chatId:"chat",partyId:observed@gen) }
            else { await sut.handleStreamPayload(payload,chatId:"chat",partyId:observed@gen) }
            check(mode, sut.activeSession?.id==expected && ended==expectedClosed && sut.localLeaveIntent==0 &&
                  (mode != "mismatched-alias-live-exact" || sut.lastLive=="old"))
        }
        if fail>0 { exit(1) }
    }
}
"""
with TemporaryDirectory() as temp:
    tmp=Path(temp); f=tmp/"Fixture.swift"
    f.write_text(fixture.replace("// @methods",actual).replace("@gen",",generation:generation" if new else ""))
    run(["swiftc","-parse-as-library",src/"Data/Models/WatchPartyModels.swift",src/"Data/Models/UserProfile.swift",f,"-o",tmp/"run"],check=True)
    run([tmp/"run"],check=True)
