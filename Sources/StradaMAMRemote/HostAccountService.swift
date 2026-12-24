#if os(macOS)
import Foundation
import Darwin

extension HostUser {
    var sessionInitials: String {
        EditorGrant.initials(from: name) ?? "U" + String(id.prefix(2))
    }
}

public final class HostAccountService: @unchecked Sendable {
    public typealias Sender = @Sendable (String, String, String) throws -> Void
    public let users: HostAccountStore
    public let grants: GrantStore
    public let send: Sender?
    public let installer: URL?
    /// Only this host-configured address can claim pre-account projects after email verification.
    public let ownerEmail: String?
    public let publicURL: URL?
    public let studioWideAccess: Bool
    public let manualRegistration: Bool
    /// Simple sign-up: a name, email and password create a working account at once, with no emailed code and no approval step.
    public let openRegistration: Bool
    public init(users: HostAccountStore, grants: GrantStore, sender: Sender?, installer: URL? = nil, ownerEmail: String? = nil, publicURL: URL? = nil, studioWideAccess: Bool = false, manualRegistration: Bool = false,
                openRegistration: Bool = false) {
        self.openRegistration = openRegistration
        self.users = users; self.grants = grants; self.send = sender; self.installer = installer
        self.manualRegistration = manualRegistration
        self.studioWideAccess = studioWideAccess
        self.publicURL = publicURL
        self.ownerEmail = ownerEmail.flatMap(HostAccountStore.normalizeEmail)
    }
}

extension HostAccountService {
    func membership(userID: String, projectID: String) throws -> HostAccountStore.ProjectMembership? {
        guard try users.user(userID) != nil else { return nil }
        if let explicit = try users.membership(userID: userID, projectID: projectID) { return explicit }
        return studioWideAccess ? .init(id: "studio-" + userID, role: "editor") : nil
    }
}

extension RemoteAPI {
    func accountPublicRoute(_ request: HTTPRequest, peer: String, now: Date) -> HTTPResponse? {
        guard request.path.hasPrefix("/v1/auth/") else { return nil }
        if request.path == "/v1/auth/status", request.method == "GET" {
            struct Status: Encodable {
                let configured: Bool, individualSignInRequired: Bool
                let phoneRequired = false
                let passwordSignIn: Bool
                let studioWideAccess: Bool
                let manualRegistration: Bool
                let openRegistration: Bool
            }
            return json(Status(configured: accountService?.send != nil, individualSignInRequired: requireAccountSignIn, passwordSignIn: accountService != nil, studioWideAccess: accountService?.studioWideAccess == true, manualRegistration: accountService?.manualRegistration == true || accountService?.openRegistration == true,
                               openRegistration: accountService?.openRegistration == true))
        }
        guard let service = accountService else { return .error(503,"Account sign-in is being configured by the host administrator.") }
        guard request.method == "POST", request.headers["content-type"]?.lowercased().hasPrefix("application/json") == true,
              request.query.isEmpty, request.body.count <= HTTPRequestParser.maxBodyBytes else { return .error(400,"Send account details in a JSON request body.") }
        do {
            switch request.path {
            case "/v1/auth/reset-password":
                struct Input: Decodable { let email, code, password: String }
                let input = try JSONDecoder().decode(Input.self,from:request.body)
                let user = try service.users.resetPassword(email:input.email,code:input.code,password:input.password,now:now)
                for session in try grants.all() where session.accountID == user.id { try grants.revoke(id:session.id) }
                try audit.append(AuditEvent(kind:.admin,editor:user.name,method:"POST",path:"auth/password-reset",detail:user.id),at:now)
                return try accountSession(user,service:service,now:now)
            case "/v1/auth/register":
                guard service.manualRegistration || service.openRegistration else { return .error(403,"Use email verification to register on this host") }
                struct Input: Decodable { let name, email, password: String }
                let input = try JSONDecoder().decode(Input.self, from: request.body)
                let created = try service.users.registerPassword(name: input.name,email: input.email,password: input.password,peer: peer,now: now)
                // Simple sign-up signs the new person in at once. The administrator's own address is never
                // handed out this way: whoever registers it still waits for approval.
                if service.openRegistration, created.email != service.ownerEmail {
                    try service.users.approve(created.id, now: now)
                    guard let approved = try service.users.user(created.id) else { throw HostAccountError.forbidden }
                    try audit.append(AuditEvent(kind: .admin,editor: approved.name,method: "POST",path: "auth/registered",detail: approved.id),at: now)
                    return try accountSession(approved, service: service, now: now)
                }
                try audit.append(AuditEvent(kind: .admin,method: "POST",path: "auth/registered-pending-approval"),at: now)
                return json(["status":"pendingApproval"])
            case "/v1/auth/login":
                struct Input: Decodable { let email, password: String }
                let input = try JSONDecoder().decode(Input.self, from: request.body)
                let user = try service.users.passwordLogin(email: input.email, password: input.password, peer: peer, now: now)
                return try accountSession(user, service: service, now: now)
            case "/v1/auth/request-code":
                struct Input: Decodable { let name: String?; let email: String }
                struct Reply: Encodable { let challenge: String; let expiresIn: Int }
                let input = try JSONDecoder().decode(Input.self, from: request.body)
                guard let send = service.send else { throw HostAccountError.unavailable }
                let id = try service.users.requestCode(name: input.name ?? "", email: input.email, peer: peer, now: now, send: send)
                try audit.append(AuditEvent(kind: .admin, method: "POST", path: "auth/code-requested", detail: id), at: now)
                return json(Reply(challenge: id, expiresIn: 600))
            case "/v1/auth/verify-code":
                struct Input: Decodable { let challenge, code: String; let name: String?; let password: String? }
                struct Reply: Encodable { let user: HostUser }
                let input = try JSONDecoder().decode(Input.self, from: request.body)
                if let password = input.password, password.count < 8 || password.utf8.count > 1024 { throw HostAccountError.weakPassword }
                var user = try service.users.verify(challenge: input.challenge, code: input.code, name: input.name, now: now)
                if let password = input.password {
                    try service.users.setPassword(password, userID: user.id)
                    for session in try grants.all() where session.accountID == user.id { try grants.revoke(id: session.id) }
                }
                if user.approvedAt == nil {
                    guard user.email == service.ownerEmail else {
                        return json(["status":"pendingApproval"])
                    }
                    // The host explicitly designates its administrator during local setup.
                    try service.users.approve(user.id, now: now)
                    guard let approved = try service.users.user(user.id) else { throw HostAccountError.forbidden }
                    user = approved
                }
                return try accountSession(user, service: service, now: now)
            default: return .error(404,"Unknown account action")
            }
        } catch let error as HostAccountError {
            let status = error == .throttled ? 429 : error == .unavailable ? 503 : error == .invalidCredentials ? 401 : error == .pendingApproval ? 403 : 400
            return .error(status,error.localizedDescription)
        } catch { return .error(400,"The account request could not be completed. Please retry.") }
    }

    private func accountSession(_ user: HostUser, service: HostAccountService, now: Date) throws -> HTTPResponse {
        if user.email == service.ownerEmail, let projects {
            for project in try projects.projects() where try !service.users.projectHasOwner(project.id) {
                try service.users.assignOwner(userID: user.id, projectID: project.id)
            }
        }
        let session = try grants.invite(name: user.name, expiresAt: now.addingTimeInterval(30*86400),
                                       now: now, accountID: user.id, initials: user.sessionInitials)
        try audit.append(AuditEvent(kind: .admin, grantID: session.grant.id, editor: user.name,
                                   method: "POST", path: "auth/verified", detail: user.id), at: now)
        struct Reply: Encodable { let user: HostUser }
        var response = json(Reply(user: user))
        response.headers.append(("Set-Cookie", sessionCookie(session.token, maxAge: 30*86400)))
        return response
    }

    func accountAuthenticatedRoute(_ request: HTTPRequest, grant: EditorGrant) throws -> HTTPResponse? {
        guard request.path == "/v1/downloads/desktop" || request.path == "/v1/account" || request.path.hasPrefix("/v1/account/") else { return nil }
        guard let accountID = grant.accountID, let service = accountService,
              let user = try service.users.user(accountID) else { return .error(403,"Register and verify your email before downloading S.A.M.") }
        if request.path == "/v1/account" { return json(user) }
        if request.path == "/v1/account/disable" {
            guard user.email == service.ownerEmail, request.method == "POST", request.query.isEmpty,
                  request.headers["content-type"]?.hasPrefix("application/json") == true else { return .error(403,"Host administrator access required") }
            struct Input: Decodable { let userID: String }
            let input = try JSONDecoder().decode(Input.self, from: request.body)
            guard input.userID != user.id else { return .error(400,"Cannot disable your own administrator account") }
            try service.users.disable(input.userID)
            for session in try grants.all() where session.accountID == input.userID { try grants.revoke(id: session.id) }
            return json(["disabled":true])
        }
        if request.path == "/v1/account/approvals" {
            guard user.email == service.ownerEmail else { return .error(403,"Host administrator access required") }
            if request.method == "GET" {
                struct Entry: Encodable { let id, name, email: String; let approved: Bool; let emailVerified: Bool; let roots: [String] }
                let entries = try service.users.usersForAdministration().filter { $0.id != user.id }.map { entry in
                    Entry(id: entry.id, name: entry.name, email: entry.email, approved: entry.approvedAt != nil, emailVerified: entry.emailVerified,
                          roots: try service.users.sourceRoots(for: entry.id))
                }
                return json(entries)
            }
            guard request.method == "POST", request.query.isEmpty, request.headers["content-type"]?.hasPrefix("application/json") == true
            else { return .error(405,"Use the account approval controls") }
            struct Approval: Decodable { let userID: String; let roots: [String] }
            guard let input = try? JSONDecoder().decode(Approval.self, from: request.body), input.roots.count <= 32,
                  input.userID != user.id else { return .error(400,"Choose an account and its media folders") }
            let protectedPaths = proxyRoots + ["/Volumes/SAM_CACHE", "/Volumes/XR/S.A.M."] +
                (projects.map { registry in
                    let parent = registry.directory.deletingLastPathComponent()
                    return [parent.lastPathComponent == "Remote" ? parent.deletingLastPathComponent().path : registry.directory.path]
                } ?? [])
            var roots: [String] = []
            for path in input.roots {
                let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                guard path.hasPrefix("/"), !path.contains("\0"), url.path != "/", url.path != "/Volumes",
                      !protectedPaths.contains(where: { protected in
                          let directory = URL(fileURLWithPath: protected).standardizedFileURL.resolvingSymlinksInPath().path
                          return directory == url.path || directory.hasPrefix(url.path + "/") || url.path.hasPrefix(directory + "/")
                      }), (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                else { return .error(400,"Choose a mounted media folder outside S.A.M. storage") }
                roots.append(url.path)
            }
            do { try service.users.approve(input.userID, adding: roots) }
            catch HostAccountError.forbidden { return .error(404,"Account unavailable") }
            return json(["approved":true])
        }
        if request.path.hasPrefix("/v1/account/") {
            guard request.method == "POST", request.query.isEmpty,
                  request.headers["content-type"]?.hasPrefix("application/json") == true else { return .error(400,"Use a JSON request body") }
            do {
                switch request.path {
                case "/v1/account/invite":
                    struct Input: Decodable { let project, email, role: String }
                    let input = try JSONDecoder().decode(Input.self, from: request.body)
                    guard let origin = service.publicURL, origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil else { return .error(503,"The host's public HTTPS address is not configured") }
                    let token = try service.users.invite(projectID: input.project, by: user.id, email: input.email, role: input.role)
                    var link = URLComponents(url: origin,resolvingAgainstBaseURL:false)!
                    link.path = "/join";link.query = nil;link.fragment = "invite="+token
                    return json(["link":link.url!.absoluteString])
                case "/v1/account/accept-invite":
                    struct Input: Decodable { let token: String }
                    let input = try JSONDecoder().decode(Input.self, from: request.body)
                    return json(["project":try service.users.accept(invite:input.token,userID:user.id)])
                case "/v1/account/revoke-member":
                    struct Input: Decodable { let project, member: String }
                    let input = try JSONDecoder().decode(Input.self, from: request.body)
                    try service.users.revoke(projectID:input.project,by:user.id,memberID:input.member)
                    return json(["revoked":true])
                default: return .error(404,"Unknown account action")
                }
            } catch { return .error(403,"The account or invitation does not have permission for this action") }
        }
        guard ["GET","HEAD"].contains(request.method) else { return .error(405,"Use GET") }
        guard let url = service.installer else { return .error(503,"The host administrator has not published an installer yet.") }
        let fd = open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd >= 0 else { return .error(503,"The installer is temporarily unavailable.") }
        let handle = FileHandle(fileDescriptor: fd,closeOnDealloc: true)
        var info = stat()
        guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else { try? handle.close(); return .error(503,"Installer unavailable") }
        let name = url.lastPathComponent.replacingOccurrences(of: "\"",with: "").replacingOccurrences(of: "\r",with: "").replacingOccurrences(of: "\n",with: "")
        return HTTPResponse(status: 200,headers:[("Content-Type","application/octet-stream"),("Cache-Control","private, no-store"),
                             ("Content-Disposition","attachment; filename=\""+name+"\"")],body:.openedFile(handle,offset:0,length:UInt64(info.st_size)))
    }
}
#endif
