#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct HostAccountTests {
    struct Fixture {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let key=SymmetricKey(size:.bits256)
        let users:HostAccountStore
        let grants:GrantStore
        let projects:StudioProjects
        let api:RemoteAPI
        init() throws {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            let catalog=try Catalog.inMemory()
            users=try HostAccountStore(path:root.appendingPathComponent("accounts.sqlite").path,key:key)
            grants=try GrantStore(path:root.appendingPathComponent("grants.sqlite").path)
            projects=try StudioProjects(directory:root.appendingPathComponent("Projects"),studio:catalog)
            let audit=try AuditLog(path:root.appendingPathComponent("audit.sqlite").path,key:key)
            api=RemoteAPI(catalog:catalog,grants:grants,proxyRoots:[root.appendingPathComponent("Proxies").path],delivery:.off,audit:audit)
            api.projects=projects
            let installer=root.appendingPathComponent("client.pkg")
            try Data("installer fixture".utf8).write(to:installer)
            api.accountService=HostAccountService(users:users,grants:grants,sender:nil,installer:installer,publicURL:URL(string:"https://sam.example.test"))
        }
        func user(_ email:String,now:Date=Date()) throws -> HostUser {
            var code=""
            let id=try users.requestCode(name:email,email:email,peer:email,now:now) {_,_,value in code=value}
            let user = try users.verify(challenge:id,code:code,now:now)
            try users.approve(user.id, now:now)
            return try #require(try users.user(user.id))
        }
        func token(_ user:HostUser) throws -> String {try grants.invite(name:user.name,accountID:user.id).token}
        func request(_ path:String,token:String?=nil,method:String="GET",query:[String:String]=[:],body:Data=Data()) -> HTTPResponse {
            var headers=["x-stradaxr":"1","content-type":"application/json"]
            if let token {headers["authorization"]="Bearer "+token}
            return api.handle(HTTPRequest(method:method,path:path,query:query,headers:headers,body:body),peer:"test")
        }
        func cleanup(){try? FileManager.default.removeItem(at:root)}
    }

    @Test func emailCodesAreSingleUseExpireAndLockAfterFiveWrongAttempts() throws {
        let f=try Fixture();defer{f.cleanup()};let now=Date()
        var code=""
        let id=try f.users.requestCode(name:"Ivan",email:" IVAN@EXAMPLE.COM ",peer:"p",now:now){_,_,value in code=value}
        #expect(throws:HostAccountError.self){_ = try f.users.requestCode(name:"Ivan",email:"ivan@example.com",peer:"p",now:now){_,_,_ in}}
        let wrong=code=="000000" ? "111111":"000000"
        for _ in 0..<5 {#expect(throws:HostAccountError.self){_ = try f.users.verify(challenge:id,code:wrong,now:now)}}
        #expect(throws:HostAccountError.self){_ = try f.users.verify(challenge:id,code:code,now:now)}
        var nextCode=""
        let next=try f.users.requestCode(name:"Ivan",email:"ivan@example.com",peer:"p",now:now.addingTimeInterval(61)){_,_,value in nextCode=value}
        let user=try f.users.verify(challenge:next,code:nextCode,now:now.addingTimeInterval(62))
        #expect(user.email=="ivan@example.com" && user.phone==nil)
        #expect(throws:HostAccountError.self){_ = try f.users.verify(challenge:next,code:nextCode,now:now.addingTimeInterval(63))}
        let expired=try f.users.requestCode(name:"Other",email:"other@example.com",peer:"p2",now:now){_,_,value in nextCode=value}
        #expect(throws:HostAccountError.self){_ = try f.users.verify(challenge:expired,code:nextCode,now:now.addingTimeInterval(601))}
    }

    @Test func failedDeliveryCannotCreateAnAccountAndInstallerRequiresVerifiedSession() throws {
        let f=try Fixture();defer{f.cleanup()}
        var deliveredID=""
        #expect(throws:HostAccountError.self){
            deliveredID = try f.users.requestCode(name:"Failure",email:"failure@example.com",peer:"p"){_,_,_ in throw HostAccountError.unavailable}
        }
        #expect(deliveredID.isEmpty)
        #expect(f.request("/v1/downloads/desktop").status==401)
        let shared=try f.grants.invite(name:"Old shared invite")
        #expect(f.request("/v1/downloads/desktop",token:shared.token).status==403)
        let verified=try f.user("verified@example.com"),token=try f.token(verified)
        #expect(f.request("/v1/downloads/desktop",token:token).status==200)
        #expect(f.request("/v1/account",token:token).status==200)
        let reopened=try HostAccountStore(path:f.root.appendingPathComponent("accounts.sqlite").path,key:f.key)
        #expect(try reopened.user(verified.id)?.email==verified.email)
    }

    @Test func publicSignInStatusDistinguishesUnconfiguredUnavailableAndReady() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        struct Status: Decodable {
            let configured, individualSignInRequired: Bool
        }
        func status() throws -> Status {
            let response = f.request("/v1/auth/status")
            try #require(response.status == 200)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(Status.self, from: data)
        }
        let initial = try status()
        #expect(!initial.configured && !initial.individualSignInRequired)
        f.api.requireAccountSignIn = true
        let unavailable = try status()
        #expect(!unavailable.configured && unavailable.individualSignInRequired)
        f.api.accountService = HostAccountService(users:f.users,grants:f.grants,sender:{_,_,_ in })
        let ready = try status()
        #expect(ready.configured && ready.individualSignInRequired)
    }

    @Test func projectListsMediaAndSettingsArePrivateUntilExplicitMembership() throws {
        let f=try Fixture();defer{f.cleanup()}
        let a=try f.user("a@example.com"),b=try f.user("b@example.com")
        let aToken=try f.token(a),bToken=try f.token(b)
        let created=f.request("/v1/projects",token:aToken,method:"POST",query:["name":"Private","customer":""])
        #expect(created.status==200)
        let project=try #require(f.projects.projects().first)
        #expect(try f.users.role(userID:a.id,projectID:project.id)=="owner")
        let list=f.request("/v1/projects",token:bToken)
        guard case .data(let listData)=list.body else {Issue.record("Missing list");return}
        #expect(try JSONDecoder().decode([StudioProject].self,from:listData).isEmpty)
        #expect(f.request("/v1/p/"+project.id+"/me",token:bToken).status==403)
        #expect(f.request("/v1/projects/"+project.id,token:bToken).status==403)
        #expect(f.request("/v1/assets",token:aToken).status==403)
        let invite=try f.users.invite(projectID:project.id,by:a.id,email:b.email,role:"viewer")
        #expect(throws:HostAccountError.self){_ = try f.users.accept(invite:invite,userID:a.id)}
        #expect(try f.users.accept(invite:invite,userID:b.id)==project.id)
        #expect(f.request("/v1/p/"+project.id+"/me",token:bToken).status==200)
        #expect(f.request("/v1/projects/"+project.id,token:bToken).status==403)
        #expect(f.request("/v1/projects/"+project.id+"/folder",token:bToken,method:"POST",query:["path":f.root.path]).status==403)
        let pendingAgain=try f.users.invite(projectID:project.id,by:a.id,email:b.email,role:"editor")
        try f.users.revoke(projectID:project.id,by:a.id,memberID:b.id)
        #expect(throws:HostAccountError.self){_ = try f.users.accept(invite:pendingAgain,userID:b.id)}
        #expect(f.request("/v1/p/"+project.id+"/me",token:bToken).status==403)
    }

    @Test func renameChangesOnlyTheOwnedProjectName() throws {
        let f=try Fixture(); defer { f.cleanup() }
        let owner=try f.user("owner@example.test"), editor=try f.user("editor@example.test")
        let token=try f.token(owner), editorToken=try f.token(editor)
        let p=try f.projects.create(name:"Rough Cut",customer:"Studio")
        _ = try f.projects.create(name:"Locked Cut",customer:"Studio")
        _ = try f.projects.create(name:"Final",customer:"Other customer")
        try f.users.assignOwner(userID:owner.id,projectID:p.id)
        let invite=try f.users.invite(projectID:p.id,by:owner.id,email:editor.email,role:"editor")
        _ = try f.users.accept(invite:invite,userID:editor.id)
        try f.projects.addFolder(f.root,to:p.id)
        let catalog=try f.projects.catalog(p.id), clip=try catalog.save(Asset(sourcePath:"/offline/take.mov"))
        func rename(_ name:String, from previous:String="Rough Cut", using session:String) -> Int {
            f.request("/v1/projects/"+p.id+"/rename",token:session,method:"POST",query:["name":name,"previous":previous]).status
        }
        #expect(rename("No",using:editorToken)==403)
        #expect(rename("  ",using:token)==400)
        #expect(rename(String(repeating:"a",count:161),using:token)==400)
        #expect(rename("locked CUT",using:token)==409)
        #expect(rename("  Final  ",using:token)==200)
        #expect(rename("Final",using:token)==200)
        #expect(rename("Old tab",using:token)==409)
        #expect(rename("FINAL",from:"Final",using:token)==200)
        #expect(try f.projects.project(p.id).name=="FINAL")
        #expect(try f.projects.sources(p.id).count==1)
        #expect(try f.projects.catalog(p.id).asset(id:clip.id)?.id==clip.id)
        #expect(f.request("/v1/p/"+p.id+"/me",token:editorToken).status==200)
    }

    final class Mailbox: @unchecked Sendable {
        private let lock=NSLock();private var saved=""
        func receive(_ code:String){lock.lock();saved=code;lock.unlock()}
        var code:String{lock.lock();defer{lock.unlock()};return saved}
    }

    @Test func completeEmailLoginGatesDownloadsAndLogoutRevokesTheSession() throws {
        let f=try Fixture();defer{f.cleanup()}
        let mail=Mailbox()
        f.api.accountService=HostAccountService(users:f.users,grants:f.grants,sender:{_,_,code in mail.receive(code)},installer:f.root.appendingPathComponent("client.pkg"),ownerEmail:"admin@example.test")
        let input=try JSONEncoder().encode(["name":"Registered User","email":"registered@example.com"])
        let sent=f.request("/v1/auth/request-code",method:"POST",body:input)
        #expect(sent.status==200)
        guard case .data(let reply)=sent.body else {Issue.record("Missing challenge");return}
        struct Challenge:Decodable{let challenge:String}
        let id=try JSONDecoder().decode(Challenge.self,from:reply).challenge
        #expect(f.request("/v1/downloads/desktop").status==401)
        let verified=f.request("/v1/auth/verify-code",method:"POST",body:try JSONEncoder().encode(["challenge":id,"code":mail.code]))
        #expect(verified.status==200)
        #expect(verified.header("Set-Cookie") == nil)
        let pending = try #require(f.users.usersForAdministration().first)
        #expect(try f.users.user(pending.id) == nil)
        #expect(f.request("/v1/downloads/desktop",token:try f.token(pending)).status==403)
        let admin = try f.user("admin@example.test")
        let adminToken = try f.token(admin)
        let approved = try JSONSerialization.data(withJSONObject:["userID":pending.id,"roots":[]])
        #expect(f.request("/v1/account/approvals",token:adminToken,method:"POST",body:approved).status==200)
        #expect(f.request("/v1/account/approvals",token:try f.token(pending)).status==403)
        let later = Date().addingTimeInterval(61)
        let next = try f.users.requestCode(name:"", email:pending.email, peer:"again", now:later) { _,_,value in mail.receive(value) }
        let signedIn=f.request("/v1/auth/verify-code",method:"POST",body:try JSONEncoder().encode(["challenge":next,"code":mail.code]))
        let cookie=try #require(signedIn.header("Set-Cookie"))
        #expect(cookie.contains("HttpOnly") && cookie.contains("SameSite=Strict"))
        let token=String(cookie.split(separator:";")[0].dropFirst(3))
        let session = try #require(try f.grants.owner(ofToken: token))
        #expect(session.initials == "RU" && session.accountID == pending.id)
        #expect(f.request("/v1/me/initials",token:token,method:"POST",query:["value":"ZZ"]).status == 409)
        #expect(f.request("/v1/downloads/desktop",token:token).status==200)
        #expect(f.request("/v1/session/end",token:token,method:"POST").status==200)
        #expect(f.request("/v1/downloads/desktop",token:token).status==401)
    }

    @Test func approvedAccountRestoresMissingInitialsFromItsIdentity() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var code = ""
        let challenge = try f.users.requestCode(name: "Áda Pérez", email: "person@example.test", peer: "initials-test") { _, _, value in code = value }
        let user = try f.users.verify(challenge: challenge, code: code)
        try f.users.approve(user.id)
        let oldSession = try f.grants.invite(name: user.name, accountID: user.id)
        #expect(oldSession.grant.initials == nil)
        let response = f.request("/v1/me", token: oldSession.token)
        #expect(response.status == 200)
        guard case .data(let payload) = response.body else { Issue.record("Missing profile"); return }
        let profile = try JSONDecoder().decode(RemoteMe.self, from: payload)
        #expect(profile.initials == "AP")
        #expect(try f.grants.grant(id: oldSession.grant.id)?.initials == "AP")
        #expect(f.request("/v1/me/initials", token: oldSession.token, method: "POST", query: ["value": "ZZ"]).status == 409)
    }

    @Test func projectWorkerPublishesVerifiedProxyAndUsesOnlyItsOwnProject() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = f.root.appendingPathComponent("cache")
        f.api.ingest = ProjectIngestService(cache:cache)
        let owner = try f.user("worker@example.test"), token = try f.token(owner)
        let project = try f.projects.create(name:"Project Ingest QA",customer:"")
        try f.users.assignOwner(userID:owner.id,projectID:project.id)
        let other = try f.user("other@example.test")
        let handoff = "/v1/projects/" + project.id + "/ingest"
        #expect(f.request(handoff,token:try f.token(other),method:"POST").status == 403)
        let server = RemoteServer(api:f.api,port:0,loopbackOnly:true)
        let port = try await server.start()
        defer { server.stop() }
        let response = f.request(handoff,token:token,method:"POST")
        guard case .data(let body) = response.body else { Issue.record("Missing handoff"); return }
        let ticket = try #require((try JSONDecoder().decode([String:String].self,from:body))["ticket"])
        var url = URLComponents(string:"stradaxr-ingest://project")!
        url.queryItems = [.init(name:"host",value:"http://localhost:\(port)"),.init(name:"id",value:project.id)]
        url.fragment = ticket
        let launchURL = try #require(url.url)
        let link = try #require(SAMIngestLink(launchURL))
        let session = try await SAMProjectIngest.connect(link)
        await #expect(throws:IngestProblem.self) { _ = try await SAMProjectIngest.connect(link) }
        await #expect(throws:IngestProblem.self) { try await session.checkStorage() }
        #expect(!FileManager.default.fileExists(atPath:cache.path))
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:false)
        try await session.checkStorage()
        let tools = try #require(FFmpegTools.locate())
        let original = f.root.appendingPathComponent("test.mov")
        let ff = Process()
        ff.executableURL = URL(fileURLWithPath:tools.ffmpeg)
        ff.arguments = ["-loglevel","error","-f","lavfi","-i","testsrc2=size=320x180:rate=24","-t","2","-c:v","prores_ks","-threads","1",original.path]
        try ff.run(); ff.waitUntilExit()
        #expect(ff.terminationStatus == 0)
        let station = UUID()
        let originalHash = try ProjectIngestClip.checksum(original)
        let id = try await session.publish(path:original.path,workstation:station) { _ in }
        let again = try await session.publish(path:original.path,workstation:station) { _ in }
        #expect(id == again)
        let catalog = try f.projects.catalog(project.id)
        let saved = try #require(try catalog.asset(id:id))
        #expect(saved.sourcePath.hasPrefix("sam-workstation://" + station.uuidString + "/"))
        let proxies = try catalog.proxies(forAsset:id)
        #expect(proxies.count == 1)
        let proxy = try #require(proxies.first)
        #expect(proxy.status == .ready && proxy.mismatch == nil && proxy.path.hasPrefix(cache.path + "/"))
        #expect(FileManager.default.fileExists(atPath:proxy.path))
        #expect(proxy.fileName == "test.mov")
        #expect(try tools.probe(path:proxy.path).embeddedAssetID == id)
        #expect(try ProjectIngestClip.checksum(original) == originalHash)
        #expect(try catalog.allAssets().count == 1)
        _ = f.request("/v1/session/end",token:token,method:"POST")
        await #expect(throws:IngestProblem.self) { try await session.checkStorage() }
    }

    @Test func approvedUsersCanAddAssignedHostFoldersAndCannotReachAdjacentFolders() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.api.accountService = HostAccountService(users:f.users,grants:f.grants,sender:nil,ownerEmail:"admin@example.test")
        let admin = try f.user("admin@example.test"), user = try f.user("editor@example.test")
        let adminToken = try f.token(admin), session = try f.token(user)
        let project = try f.projects.create(name:"Sources",customer:"")
        try f.users.assignOwner(userID:user.id,projectID:project.id)
        let folder = f.root.appendingPathComponent("Allowed")
        let child = folder.appendingPathComponent("Day One")
        let sibling = f.root.appendingPathComponent("Adjacent")
        try FileManager.default.createDirectory(at:child,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:sibling,withIntermediateDirectories:true)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at:link, withDestinationURL:sibling)
        func approve(_ path: String) throws -> HTTPResponse {
            let body = try JSONSerialization.data(withJSONObject:["userID":user.id,"roots":[path]])
            return f.request("/v1/account/approvals",token:adminToken,method:"POST",body:body)
        }
        #expect(try approve(f.projects.directory.path).status == 400)
        #expect(try approve(folder.path).status == 200)
        let add = "/v1/projects/" + project.id + "/folder"
        #expect(f.request(add,token:session,method:"POST",query:["path":child.path]).status == 200)
        #expect(f.request(add,token:session,method:"POST",query:["path":sibling.path]).status == 403)
        #expect(f.request(add,token:session,method:"POST",query:["path":link.path]).status == 403)
        #expect(try f.projects.sources(project.id).count == 1)
    }

    @Test func corruptAndOutOfOrderProxyWritesNeverBecomeProjectMedia() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let user = try f.user("editor@example.test"), token = try f.token(user)
        let project = try f.projects.create(name:"Validate",customer:"")
        try f.users.assignOwner(userID:user.id,projectID:project.id)
        let cache = f.root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:false)
        f.api.ingest = ProjectIngestService(cache:cache)
        let grant = try #require(try f.grants.authenticate(token:token))
        let ticket = f.api.ingest.ticket(project:project.id,grant:grant.id)
        let key = try #require(f.api.ingest.connect(ticket,now:Date())?.0)
        let station = UUID()
        var asset = Asset(sourcePath:"/unmounted/camera.mov",fileSize:4)
        asset.fingerprint = "4-abcd"
        var clip = ProjectIngestClip(asset:asset,workstation:station,proxyBytes:4,proxySHA256:String(repeating:"a",count:64))
        func call(_ action:String, body:Data=Data(), headers:[String:String]=[:]) -> HTTPResponse {
            var fields = headers
            fields["authorization"] = "Bearer " + key
            fields["x-stradaxr"] = "1"
            return f.api.handle(HTTPRequest(method:"POST",path:"/v1/ingest/" + action,headers:fields,body:body),peer:"fixture")
        }
        func value(_ response:HTTPResponse,_ key:String) throws -> String {
            guard case .data(let body) = response.body else { throw ProjectError.missing }
            return try #require((try JSONDecoder().decode([String:String].self,from:body))[key])
        }
        asset.id = try value(call("lookup",body:try JSONEncoder().encode(clip)), "renderID")
        clip = ProjectIngestClip(asset:asset,workstation:station,proxyBytes:4,proxySHA256:String(repeating:"a",count:64))
        let manifest = try JSONEncoder().encode(clip)
        let id = try value(call("begin",body:manifest),"job")
        func write(_ offset:Int,_ bytes:[UInt8]) -> Int {
            call("chunk",body:Data(bytes),headers:["x-ingest-job":id,"x-ingest-offset":String(offset)]).status
        }
        #expect(write(1,[1]) == 409)
        #expect(write(0,[1,2]) == 200)
        #expect(try value(call("begin",body:manifest),"offset") == "2")
        #expect(call("finish",headers:["x-ingest-job":id]).status == 409)
        #expect(write(2,[3,4]) == 200)
        #expect(call("finish",headers:["x-ingest-job":id]).status == 422)
        #expect(try value(call("begin",body:manifest),"offset") == "0")
        #expect(try f.projects.catalog(project.id).allAssets().isEmpty)
    }

    @Test func misconfiguredRequiredAccountsNeverFallBackToSharedStudioAccess() throws {
        let f=try Fixture();defer{f.cleanup()}
        let legacy=try f.grants.invite(name:"Studio owner")
        f.api.accountService=nil;f.api.requireAccountSignIn=true
        #expect(f.request("/v1/assets",token:legacy.token).status==403)
        #expect(f.request("/v1/downloads/desktop",token:legacy.token).status==403)
    }

    @Test func anUnknownEmailCanProveOwnershipBeforeSupplyingItsName() throws {
        let f=try Fixture();defer{f.cleanup()};var code=""
        let id=try f.users.requestCode(name:"",email:"new@example.com",peer:"p"){_,_,value in code=value}
        #expect(throws:HostAccountError.self){_ = try f.users.verify(challenge:id,code:code)}
        let user=try f.users.verify(challenge:id,code:code,name:"New User")
        #expect(user.name=="New User" && user.email=="new@example.com")
    }

    @Test func parserKeepsAccountDataOutOfURLsAndRejectsOversizedOrAmbiguousBodies() throws {
        let body=Data("{\"email\":\"user@example.com\"}".utf8)
        let head="POST /v1/auth/request-code HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        if case .incomplete=HTTPRequestParser.parse(Data(head.utf8)) {} else {Issue.record("Should wait for complete body")}
        if case .request(let request,let consumed)=HTTPRequestParser.parse(Data(head.utf8)+body) {
            #expect(request.body==body && request.query.isEmpty && consumed==head.utf8.count+body.count)
        } else {Issue.record("Expected JSON request")}
        var reused=Data(repeating:0,count:20000);reused.append(Data(head.utf8)+body);reused.removeFirst(20000)
        if case .request(let request,let consumed)=HTTPRequestParser.parse(reused) {
            #expect(request.body==body && consumed==head.utf8.count+body.count)
        } else {Issue.record("Account JSON must parse after an earlier keep-alive request")}
        if case .invalid=HTTPRequestParser.parse(Data("POST /v1/auth/request-code HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 8\r\n\r\n".utf8)) {} else {Issue.record("Duplicate length must fail")}
        if case .invalid=HTTPRequestParser.parse(Data("POST /v1/auth/request-code HTTP/1.1\r\nContent-Length: 9999999\r\n\r\n".utf8)) {} else {Issue.record("Oversized body must fail")}
    }
}
#endif
