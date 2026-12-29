"""Run production channel hydration against injected responses; no network, accounts or credentials."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import sys
tests=Path(__file__).resolve().parent
src=(Path(sys.argv[1]) if len(sys.argv)>1 else tests.parent)/"sloosh/Sources"
repo=(src/"Data/Repositories/MessengerRepository.swift").read_text()
model=(src/"Data/Models/MessengerModels.swift").read_text()
def method(prefix):
    start=repo.index("    public func "+prefix+"(")
    return repo[start:repo.index("\n    }",start)+6]
actual=method("parseChannelDict")+"\n"+method("fetchSubscribedChannels")
actual=actual.replace("URLSession.shared","FakeHTTP.shared").replace("UserDefaults.standard","testStore")
start=model.index("public struct ChannelModel:")
end=model.index("    public init(from decoder:", start)
model=model[start:end]+"\n}"
fixture=r"""
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
private let suiteName = "channels.fixture."+UUID().uuidString
private let testStore = UserDefaults(suiteName:suiteName)!
struct TestUser { var id="owner"; var isAnonymous=false }
final class AuthRepository { static let shared=AuthRepository(); var currentUser:TestUser?=TestUser() }
enum TagValidator { static func sanitize(_ value:String)->String { value } }
enum MessageMutation { static func validKey(_ value:String)->Bool { !value.isEmpty } }
enum ChannelPolicy { static func muteDefaultsKey(accountId:String,channelId:String)->String { accountId+"-"+channelId } }
@MainActor final class SlooshRealtimeClient {
    static let shared=SlooshRealtimeClient(); let isConnected=false
    func subscribeChannels(ids:[String]) {}
}
@MainActor final class FakeHTTP {
    static let shared=FakeHTTP()
    var replies=[String:(Int,String)]()
    func data(from url:URL) async throws ->(Data,URLResponse) {
        precondition(url.host=="fixture.invalid")
        let r=replies[url.path]!
        return (Data(r.1.utf8),HTTPURLResponse(url:url,statusCode:r.0,httpVersion:nil,headerFields:nil)!)
    }
}
@MainActor final class Sut {
    var subscribedChannels = [ChannelModel(tag:"cached", name:"Cached", ownerId:"other", ownerName:"Other")]
    var publicChannels=[ChannelModel]()
    let accountScope="owner"
    var channelMutedIds=Set<String>()
    var cache=[ChannelModel](), mutations=[String]()
    func makeURL(path:String) async -> URL? { URL(string:"https://fixture.invalid/"+path) }
    func savePublicChannelsToDisk(_ rows:[ChannelModel]) {}
    func loadSubscribedChannelsFromDisk(userId:String)->[ChannelModel] { cache }
    func saveSubscribedChannelsToDisk(_ list:[ChannelModel],userId:String) { cache=list }
    func confirmedWrite(_ url:URL,method:String) async->Bool { mutations.append(method); return true }
    func evaluateIncomingChannelNotifications(channels:[ChannelModel],currentUserId:String) {}
    // @methods
}
@main struct Run {
    @MainActor static func main() async {
        defer { testStore.removePersistentDomain(forName:suiteName) }
        let one = #"{"c":{"name":"Fresh","ownerId":"other"}}"#
        let sub = #"{"c":{"isMuted":true}}"#
        // name, subscription status/body, directory body, expected displayed name
        let cases: [(String,Int,String,String,String?)] = [
            ("valid",200,sub,one,"Fresh"),
            ("unknown-embedded-id",200,sub,#"{"c":{"id":"stale","name":"Fresh","ownerId":"other"}}"#,"Fresh"),
            ("empty-embedded-id",200,sub,#"{"c":{"id":"","name":"Fresh","ownerId":"other"}}"#,"Fresh"),
            ("bad-directory",200,sub,"oops","Cached"),
            ("unreadable-row",200,sub,#"{"c":"unreadable"}"#,"Cached"),
            ("bad-subscriptions",200,"{",one,"Cached"),
            ("unavailable-subscriptions",503,"null",one,"Cached"),
            ("empty-directory",200,sub,"null",nil),
            ("confirmed-not-subscribed",200,"null",one,nil)
        ]
        var failures=0
        for (name,status,subBody,directory,expectedName) in cases {
            let sut=Sut()
            sut.subscribedChannels[0].id="c"
            sut.cache=sut.subscribedChannels
            FakeHTTP.shared.replies=["/channels":(200,directory),"/user_channel_subscriptions/owner":(status,subBody)]
            let list=await sut.fetchSubscribedChannels()
            let expectedIds=expectedName == nil ? [] : ["c"]
            let ok=list.map(\.id)==expectedIds && list.first?.name==expectedName && sut.cache==list && sut.mutations.isEmpty
            print("\(ok ? "PASS":"FAIL") \(name): displayed=\(list.map(\.id)), remote mutations=\(sut.mutations.count)")
            if !ok { failures+=1 }
        }
        if failures>0 { exit(1) }
    }
}
"""
with TemporaryDirectory() as tmp:
    target=Path(tmp); f=target/"Fixture.swift"
    f.write_text(fixture.replace("// @methods",actual)+"\n"+model)
    run(["swiftc","-parse-as-library",f,"-o",target/"run"],check=True)
    run([target/"run"],check=True)
