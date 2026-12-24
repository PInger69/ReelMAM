#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct PasswordAccountTests {
    @Test func manualRegistrationCannotGrantOwnerAccessOrReplacePasswords() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        f.api.accountService=HostAccountService(users:f.users,grants:f.grants,sender:nil,ownerEmail:"admin@example.test",studioWideAccess:true,manualRegistration:true)
        let password="manual pilot password example"
        let registration=try JSONSerialization.data(withJSONObject:["name":"Admin","email":"admin@example.test","password":password])
        let result=f.request("/v1/auth/register",method:"POST",body:registration)
        #expect(result.status == 200 && result.header("Set-Cookie") == nil)
        let pending=try #require(try f.users.usersForAdministration().first)
        #expect(pending.approvedAt == nil && !pending.emailVerified)
        let login=try JSONSerialization.data(withJSONObject:["email":pending.email,"password":password])
        #expect(f.request("/v1/auth/login",method:"POST",body:login).status == 403)
        let replacement=try JSONSerialization.data(withJSONObject:["name":"Attacker","email":pending.email,"password":"unapproved replacement password"])
        #expect(f.request("/v1/auth/register",method:"POST",body:replacement).status == 400)
        try f.users.approve(pending.id)
        #expect(f.request("/v1/auth/login",method:"POST",body:login).header("Set-Cookie") != nil)
        #expect(try f.users.passwordLogin(email:pending.email,password:password,peer:"test",now:Date()).id == pending.id)
    }

    @Test func simpleSignUpSignsInAtOnceButNeverHandsOutTheAdministratorAddress() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        f.api.accountService=HostAccountService(users:f.users,grants:f.grants,sender:nil,ownerEmail:"admin@example.test",studioWideAccess:true,openRegistration:true)
        let password="simple sign-up password example"
        let member=try JSONSerialization.data(withJSONObject:["name":"Member","email":"member@example.test","password":password])
        #expect(f.request("/v1/auth/register",method:"POST",body:member).header("Set-Cookie") != nil)
        #expect(try f.users.passwordLogin(email:"member@example.test",password:password,peer:"test",now:Date()).approvedAt != nil)
        #expect(f.request("/v1/auth/register",method:"POST",body:member).status == 400)
        let admin=try JSONSerialization.data(withJSONObject:["name":"Admin","email":"admin@example.test","password":password])
        let claimed=f.request("/v1/auth/register",method:"POST",body:admin)
        #expect(claimed.status == 200 && claimed.header("Set-Cookie") == nil)
        let login=try JSONSerialization.data(withJSONObject:["email":"admin@example.test","password":password])
        #expect(f.request("/v1/auth/login",method:"POST",body:login).status == 403)
    }

    @Test func passwordRequiresEmailProofApprovalAndSurvivesRestart() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let now=Date(),password="a long unique test password"
        var code=""
        f.api.accountService=HostAccountService(users:f.users,grants:f.grants,sender:{_,_,value in
            // Test routes below use a separate synchronized outbox.
            _ = value
        })
        let challenge=try f.users.requestCode(name:"Editor",email:"editor@example.test",peer:"test",now:now){_,_,value in code=value}
        let input=try JSONSerialization.data(withJSONObject:["challenge":challenge,"code":code,"password":password])
        let registered=f.request("/v1/auth/verify-code",method:"POST",body:input)
        #expect(registered.status == 200)
        #expect(registered.header("Set-Cookie") == nil)
        let pending=try #require(try f.users.usersForAdministration().first)
        #expect(throws:HostAccountError.pendingApproval){_ = try f.users.passwordLogin(email:pending.email,password:password,peer:"test",now:now)}
        try f.users.approve(pending.id)
        let reopened=try HostAccountStore(path:f.root.appendingPathComponent("accounts.sqlite").path,key:f.key)
        #expect(try reopened.passwordLogin(email:" EDITOR@example.test ",password:password,peer:"test",now:now).id == pending.id)
        #expect(throws:HostAccountError.invalidCredentials){_ = try reopened.passwordLogin(email:pending.email,password:"wrong password",peer:"test",now:now)}
        #expect(throws:HostAccountError.invalidCredentials){_ = try reopened.passwordLogin(email:"unknown@example.test",password:password,peer:"test",now:now)}
        let login=try JSONSerialization.data(withJSONObject:["email":pending.email,"password":password])
        #expect(f.request("/v1/auth/login",method:"POST",body:login).header("Set-Cookie") != nil)
        #expect(f.request("/v1/auth/verify-code",method:"POST",body:input).status == 400)
    }

    @Test func studioAccessIncludesExistingAndFutureProjectsAndDisableEndsAccess() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let editor=try f.user("editor@example.test"),token=try f.token(editor)
        let before=try f.projects.create(name:"Before approval",customer:"")
        #expect(f.request("/v1/p/"+before.id+"/me",token:token).status == 403)
        f.api.accountService=HostAccountService(users:f.users,grants:f.grants,sender:nil,studioWideAccess:true)
        let after=try f.projects.create(name:"Future project",customer:"")
        for project in [before,after] {
            #expect(f.request("/v1/p/"+project.id+"/me",token:token).status == 200)
            #expect(f.request("/v1/projects/"+project.id,token:token).status == 403)
        }
        let projects=f.request("/v1/projects",token:token)
        guard case .data(let bytes)=projects.body else { Issue.record("Expected JSON");return }
        #expect(try JSONSerialization.jsonObject(with:bytes) as? [[String:Any]] != nil)
        #expect(String(decoding:bytes,as:UTF8.self).contains(after.id))
        try f.users.disable(editor.id)
        #expect(f.request("/v1/p/"+before.id+"/me",token:token).status == 403)
        #expect(f.request("/v1/projects",token:token).status == 403)
    }

    @Test func passwordRecoveryInvalidatesExistingSessions() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let user=try f.user("editor@example.test",now:Date().addingTimeInterval(-120)),token=try f.token(user)
        var code=""
        let challenge=try f.users.requestCode(name:"",email:user.email,peer:"recovery"){_,_,value in code=value}
        let input=try JSONSerialization.data(withJSONObject:["challenge":challenge,"code":code,"password":"replacement test password"])
        #expect(f.request("/v1/auth/verify-code",method:"POST",body:input).status == 200)
        #expect(f.request("/v1/me",token:token).status == 401)
        #expect(try f.users.passwordLogin(email:user.email,password:"replacement test password",peer:"test",now:Date()).id == user.id)
    }

    @Test func passwordAttemptsAreThrottledAndWeakPasswordsRejected() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let user=try f.user("editor@example.test")
        #expect(throws:HostAccountError.weakPassword){try f.users.setPassword("short",userID:user.id)}
        try f.users.setPassword("a sufficiently long password",userID:user.id)
        for _ in 0..<10 {
            #expect(throws:HostAccountError.invalidCredentials){_ = try f.users.passwordLogin(email:user.email,password:"wrong",peer:"test",now:Date())}
        }
        #expect(throws:HostAccountError.throttled){_ = try f.users.passwordLogin(email:user.email,password:"a sufficiently long password",peer:"test",now:Date())}
    }
}
#endif
