#if os(macOS)
import Foundation
import Testing
@testable import StradaMAMRemote

@Suite struct PasswordResetTests {
    @Test func administratorResetIsBoundToAccountExpiresAndIsSingleUse() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let user=try f.user("admin@example.test"),now=Date()
        try f.users.setPassword("old-pass",userID:user.id)
        let token=try f.users.issuePasswordReset(userID:user.id,now:now)
        #expect(throws:HostAccountError.invalidCode){_ = try f.users.resetPassword(email:"other@example.test",code:token,password:"new-pass",now:now)}
        #expect(throws:HostAccountError.invalidCode){_ = try f.users.resetPassword(email:user.email,code:token,password:"new-pass",now:now.addingTimeInterval(301))}
        #expect(try f.users.resetPassword(email:user.email,code:token,password:"new-pass",now:now).id == user.id)
        #expect(throws:HostAccountError.invalidCode){_ = try f.users.resetPassword(email:user.email,code:token,password:"another-pass",now:now)}
        for _ in 0..<12 {
            #expect(try f.users.passwordLogin(email:user.email,password:"new-pass",peer:"test",now:now).id == user.id)
        }
    }
    @Test func resetEndpointRevokesOldSessionAndSignsInWithNewPassword() throws {
        let f=try HostAccountTests.Fixture();defer{f.cleanup()}
        let user=try f.user("admin@example.test"),old=try f.token(user)
        let code=try f.users.issuePasswordReset(userID:user.id)
        let body=try JSONSerialization.data(withJSONObject:["email":user.email,"code":code,"password":"new-pass"])
        let response=f.request("/v1/auth/reset-password",method:"POST",body:body)
        #expect(response.status == 200 && response.header("Set-Cookie") != nil)
        #expect(f.request("/v1/me",token:old).status == 401)
        #expect(f.request("/v1/auth/reset-password",method:"POST",body:body).status == 400)
    }
}
#endif
