import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct AllohaAccountCatalogOriginTests {
    final class Result: @unchecked Sendable {
        var handled = false
        var request: URLRequest?
    }
    static func main() {
        typealias Policy = AllohaAccountCatalogOriginPolicy
        let base = "https://api.alloha.tv"
        let key = "synthetic-account-key-fixture"
        let query = [URLQueryItem(name:"token", value:key), URLQueryItem(name:"kp", value:"90001")]
        var count = 0
        func check(_ condition: Bool, _ label: String) { precondition(condition,label); count += 1 }
        for valid in [base, base+"/", " HTTPS://API.ALLOHA.TV:443/ "] {
            check(Policy.approvedBase(valid) == base, "Canonical provider config remains approved")
            check(Policy.lookupURL(configuredBase:valid,queryItems:query)?.absoluteString == base+"/?token="+key+"&kp=90001", "Current query bytes unchanged")
        }
        for invalid in ["https://evil.invalid", "https://api.alloha.tv.evil.invalid", "http://api.alloha.tv", "https://api.alloha.tv:444", "https://api.alloha.tv/path", "https://api.alloha.tv/?extra=1", "https://api.alloha.tv#fragment", "https://user@api.alloha.tv", "https://api.alloha.tv@evil.invalid", "https://api.alloha.tv.", "https://proxy.alloha.tv", "file:///tmp/fixture", "", "bad url"] {
            check(Policy.approvedBase(invalid) == nil, "Unapproved config does not gain credential authority")
            check(Policy.lookupURL(configuredBase:invalid,queryItems:query)?.absoluteString == base+"/?token="+key+"&kp=90001", "Invalid config falls back without disclosing query to unknown origin")
        }
        let originalURL=Policy.lookupURL(configuredBase:base,queryItems:query)!
        let legitimate=URL(string:base+":443/v1/catalog?token="+key)!
        for forbidden in [URL(string:"https://evil.invalid/?token="+key)!,URL(string:"http://api.alloha.tv/?token="+key)!,URL(string:"https://api.alloha.tv:444/?token="+key)!,URL(string:"https://api.alloha.tv.evil.invalid/?token="+key)!] {
            check(!Policy.isApprovedRequestURL(forbidden), "Provider account URL cannot change origin or downgrade")
        }
        check(Policy.isApprovedRequestURL(legitimate),"Same secure provider origin path remains valid")
        let session=URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }
        let task=session.dataTask(with:originalURL)
        defer { task.cancel() } // inert; never resume
        let delegate=AllohaAccountCatalogRedirectDelegate()
        let response=HTTPURLResponse(url:originalURL,statusCode:302,httpVersion:nil,headerFields:nil)!
        for (next,allowed) in [(legitimate,true),(URL(string:"https://evil.invalid/?token="+key)!,false),(URL(string:"http://api.alloha.tv/?token="+key)!,false),(URL(string:"https://other@api.alloha.tv/")!,false)] {
            let result=Result();delegate.urlSession(session,task:task,willPerformHTTPRedirection:response,newRequest:URLRequest(url:next)){request in result.handled=true;result.request=request}
            check(result.handled,"Delegate returns a decision")
            check((result.request != nil) == allowed,"Actual delegate gate prevents unauthorized redirects")
        }
        let badResponse=HTTPURLResponse(url:URL(string:"https://evil.invalid")!,statusCode:302,httpVersion:nil,headerFields:nil)!
        let result=Result();delegate.urlSession(session,task:task,willPerformHTTPRedirection:badResponse,newRequest:URLRequest(url:legitimate)){request in result.handled=true;result.request=request}
        check(result.handled && result.request == nil,"Cannot follow a chain that already left approved provider")
        print("PASS \(count) legacy Alloha account origin and inert redirect checks")
    }
}
