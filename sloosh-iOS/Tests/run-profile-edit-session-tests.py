"""Exercise the actual production updateUserProfile entry point without hitting Firebase."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import sys

tests = Path(__file__).resolve().parent
src = (Path(sys.argv[1]) if len(sys.argv) > 1 else tests.parent) / "sloosh/Sources"
source = (src / "Data/Repositories/AuthRepository.swift").read_text()
start = source.index("    public func updateUserProfile(")
end = source.index("\n    }", start) + len("\n    }")
method = source[start:end].replace("UserDefaults.standard", "testStore")
harness = r"""
import Foundation
private let suiteName = "profile-edit.fixture." + UUID().uuidString
private let testStore = UserDefaults(suiteName:suiteName)!
extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
enum TagValidator {
    static func sanitize(_ value: String)->String { value }
    static func validate(_ value: String)->(isValid:Bool,message:String) { (true,"") }
}
@MainActor final class MessengerRepository {
    static let shared = MessengerRepository()
    func checkUserTagAvailability(tag:String) async -> (isAvailable:Bool,message:String) { (true,"") }
    func claimUserTag(_ tag:String,userId:String) async -> Bool { true }
    func releaseUserTag(_ tag:String) async {}
    func syncCurrentUserProfile() async {}
}
@MainActor final class AuthFixture {
    var currentUser: UserProfile?
    var tokenRefreshGeneration = 0
    let userDefaultsKey = "profile"
    var atRefresh: () -> Void = {}
    var response: CheckedContinuation<Void, Never>?
    func ensureFreshToken() async -> String? { atRefresh(); return currentUser?.idToken }
    func updateDisplayName(idToken:String,name:String) async {
        await withCheckedContinuation { self.response = $0 }
    }
    func saveUser(_ user:UserProfile) {
        currentUser = user
        testStore.set(try! JSONEncoder().encode(user),forKey:userDefaultsKey)
    }
    func simulateSignOut() {
        tokenRefreshGeneration += 1
        currentUser = nil
        testStore.removeObject(forKey:userDefaultsKey)
    }
    // @method
}
@main struct Run {
    @MainActor static func main() async {
        defer { testStore.removePersistentDomain(forName:suiteName) }
        func person(_ id:String,_ epoch:String) -> UserProfile {
            UserProfile(id:id, displayName:id, isAnonymous:false, idToken:"id-"+epoch,refreshToken:"r-"+epoch)
        }
        var mismatches = [String]()
        for mode in ["logout","other","same-relogin","rotate"] {
            let sut = AuthFixture()
            let a = person("a","old")
            sut.saveUser(a)
            if mode == "rotate" { sut.atRefresh = { sut.saveUser(person("a","fresh")) } }
            let pending = Task { await sut.updateUserProfile(displayName:"Edited",tag:nil,photoURL:nil) }
            while sut.response == nil { await Task.yield() }
            if mode == "logout" { sut.simulateSignOut() }
            if mode == "other" { sut.saveUser(person("b","other")) }
            if mode == "same-relogin" { sut.simulateSignOut(); sut.saveUser(person("a","new-login")) }
            sut.response!.resume()
            let res = await pending.value
            let expected: (String?,String?,Bool,String?)
            switch mode {
            case "logout": expected=(nil,nil,false,nil)
            case "other": expected=("b","id-other",false,"b")
            case "same-relogin": expected=("a","id-new-login",false,"a")
            default: expected=("a","id-fresh",true,"Edited")
            }
            let saved = testStore.data(forKey:sut.userDefaultsKey).flatMap { try? JSONDecoder().decode(UserProfile.self,from:$0) }
            let ok = sut.currentUser?.id == expected.0 && sut.currentUser?.idToken == expected.1 && res.success == expected.2 && sut.currentUser?.displayName == expected.3 && saved == sut.currentUser
            print("\(ok ? "PASS" : "FAIL") profile \(mode): expected session, metadata and persisted state")
            if !ok { mismatches.append(mode) }
        }
        if !mismatches.isEmpty { exit(1) }
    }
}
"""
with TemporaryDirectory() as tmp:
    target=Path(tmp); fixture=target/"Fixture.swift"
    fixture.write_text(harness.replace("// @method",method))
    run(["swiftc","-parse-as-library",src/"Data/Models/UserProfile.swift",fixture,"-o",target/"run"],check=True)
    run([target/"run"],check=True)
