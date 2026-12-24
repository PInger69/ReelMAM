#if os(macOS)
import CryptoKit
import CommonCrypto
import Foundation
import GRDB

public struct HostUser: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "hostUser"
    public let id, name, email: String
    public var phone: String?
    public let verifiedAt: Date
    public var disabled: Bool
    public var approvedAt: Date? = nil
    public var emailVerified: Bool = true
}

public enum HostAccountError: Error, LocalizedError, Equatable {
    case invalidProfile, throttled, invalidCode, unavailable, forbidden, weakPassword, invalidCredentials, pendingApproval, accountExists
    public var errorDescription: String? {
        switch self {
        case .accountExists: return "An account already uses this email. Sign in or contact the administrator."
        case .weakPassword: return "Use a password of at least 8 characters (up to 1024 UTF-8 bytes)."
        case .invalidCredentials: return "Email or password is incorrect."
        case .pendingApproval: return "Your account is awaiting administrator approval."
        case .invalidProfile: return "Enter your name and a valid email address."
        case .throttled: return "Too many sign-in attempts. Please wait before trying again."
        case .invalidCode: return "That code is invalid or expired. Request a new code."
        case .unavailable: return "Email sign-in is not configured on this host yet."
        case .forbidden: return "This account does not have access to that project."
        }
    }
}

/// Host-owned users and project memberships. Short-lived codes are stored only as keyed hashes.
public final class HostAccountStore: @unchecked Sendable {
    private let db: DatabaseQueue
    private let key: SymmetricKey
    public init(path: String? = nil, key: SymmetricKey) throws {
        self.key = key
        db = try path.map { try DatabaseQueue(path: $0) } ?? DatabaseQueue()
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS hostUser (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, email TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    phone TEXT, verifiedAt DATETIME NOT NULL, disabled BOOLEAN NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS emailChallenge (
                    id TEXT PRIMARY KEY, email TEXT NOT NULL, name TEXT NOT NULL, codeHash BLOB NOT NULL,
                    peerHash TEXT NOT NULL, createdAt DATETIME NOT NULL, expiresAt DATETIME NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0, consumed BOOLEAN NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS challengeEmail ON emailChallenge(email, createdAt);
                CREATE INDEX IF NOT EXISTS challengePeer ON emailChallenge(peerHash, createdAt);
                CREATE TABLE IF NOT EXISTS accountProject (
                    projectID TEXT NOT NULL, userID TEXT NOT NULL REFERENCES hostUser(id), role TEXT NOT NULL,
                    PRIMARY KEY(projectID,userID));
                CREATE TABLE IF NOT EXISTS accountProjectMembership (
                    projectID TEXT NOT NULL, userID TEXT NOT NULL, membershipID TEXT NOT NULL,
                    PRIMARY KEY(projectID,userID),
                    FOREIGN KEY(projectID,userID) REFERENCES accountProject(projectID,userID) ON DELETE CASCADE);
                CREATE TRIGGER IF NOT EXISTS accountProjectMembershipInsert AFTER INSERT ON accountProject
                BEGIN
                    INSERT INTO accountProjectMembership VALUES (new.projectID,new.userID,lower(hex(randomblob(16))));
                END;
                INSERT OR IGNORE INTO accountProjectMembership
                    SELECT projectID,userID,lower(hex(randomblob(16))) FROM accountProject;
                CREATE TABLE IF NOT EXISTS accountInvite (
                    tokenHash TEXT PRIMARY KEY, projectID TEXT NOT NULL, email TEXT NOT NULL,
                    role TEXT NOT NULL, expiresAt DATETIME NOT NULL, used BOOLEAN NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS accountPassword (
                    userID TEXT PRIMARY KEY REFERENCES hostUser(id), salt BLOB NOT NULL,
                    hash BLOB NOT NULL, rounds INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS hostPasswordReset (
                    tokenHash TEXT PRIMARY KEY,userID TEXT NOT NULL REFERENCES hostUser(id),
                    expiresAt DATETIME NOT NULL,consumed BOOLEAN NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS passwordAttempt (
                    email TEXT NOT NULL, peer TEXT NOT NULL, createdAt DATETIME NOT NULL);
                CREATE INDEX IF NOT EXISTS passwordAttemptTime ON passwordAttempt(createdAt);
                CREATE TABLE IF NOT EXISTS accountSourceRoot (
                    userID TEXT NOT NULL REFERENCES hostUser(id), path TEXT NOT NULL,
                    PRIMARY KEY(userID,path));
                """)
            if try !db.columns(in: "hostUser").contains(where: { $0.name == "emailVerified" }) {
                try db.execute(sql: "ALTER TABLE hostUser ADD COLUMN emailVerified BOOLEAN NOT NULL DEFAULT 1")
            }
            if try !db.columns(in: "hostUser").contains(where: { $0.name == "approvedAt" }) {
                try db.execute(sql: "ALTER TABLE hostUser ADD COLUMN approvedAt DATETIME")
            }
        }
    }
    public static func normalizeEmail(_ raw: String) -> String? {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pieces=email.split(separator:"@",omittingEmptySubsequences:false)
        guard email.count<=254,pieces.count==2,!pieces[0].isEmpty,pieces[0].count<=64,
              !pieces[0].hasPrefix("."),!pieces[0].hasSuffix("."),!pieces[0].contains(".."),
              pieces[0].utf8.allSatisfy({(97...122).contains($0)||(48...57).contains($0)||Array(".!#$%&'*+-/=?^_`{|}~".utf8).contains($0)}) else {return nil}
        let labels=pieces[1].split(separator:".",omittingEmptySubsequences:false)
        guard labels.count>=2,labels.allSatisfy({label in
            !label.isEmpty && label.count<=63 && !label.hasPrefix("-") && !label.hasSuffix("-") && label.utf8.allSatisfy({(97...122).contains($0)||(48...57).contains($0)||$0==45})
        }) else {return nil}
        return email
    }
    private func codeHash(_ id: String, _ code: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data((id+":"+code).utf8), using: key))
    }
    /// The sender receives the code transiently. Failure invalidates the challenge; no session is issued.
    public func requestCode(name rawName: String, email rawEmail: String, peer: String, now: Date = Date(),
                            send: (String, String, String) throws -> Void) throws -> String {
        guard let email = Self.normalizeEmail(rawEmail) else { throw HostAccountError.invalidProfile }
        let existing = try db.read { try HostUser.filter(Column("email") == email).fetchOne($0) }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = existing?.name ?? name
        guard resolvedName.count <= 160,
              !resolvedName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw HostAccountError.invalidProfile }
        let id = UUID().uuidString, code = String(format: "%06u", UInt32.random(in: 0..<1_000_000))
        let peerHash = GrantStore.hash(peer)
        try db.write { db in
            let recent = now.addingTimeInterval(-900)
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emailChallenge WHERE (email=? OR peerHash=?) AND createdAt>?", arguments: [email,peerHash,recent]) ?? 0
            let last = try Date.fetchOne(db, sql: "SELECT MAX(createdAt) FROM emailChallenge WHERE email=?", arguments: [email])
            guard count < 10, last.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { throw HostAccountError.throttled }
            try db.execute(sql: "UPDATE emailChallenge SET consumed=1 WHERE email=?", arguments: [email])
            try db.execute(sql: "INSERT INTO emailChallenge(id,email,name,codeHash,peerHash,createdAt,expiresAt) VALUES (?,?,?,?,?,?,?)",
                           arguments: [id,email,resolvedName,codeHash(id,code),peerHash,now,now.addingTimeInterval(600)])
            try db.execute(sql: "DELETE FROM emailChallenge WHERE createdAt<?", arguments: [now.addingTimeInterval(-86400)])
        }
        do { try send(resolvedName,email,code) }
        catch {
            try? db.write { try $0.execute(sql: "UPDATE emailChallenge SET consumed=1 WHERE id=?", arguments: [id]) }
            throw HostAccountError.unavailable
        }
        return id
    }
    public func verify(challenge id: String, code: String, name: String? = nil, now: Date = Date()) throws -> HostUser {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else { throw HostAccountError.invalidCode }
        // Commit failed attempts too: throwing inside the transaction would roll them back.
        let user: HostUser? = try db.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM emailChallenge WHERE id=?", arguments: [id]),
                  !(row["consumed"] as Bool), (row["attempts"] as Int) < 5,
                  (row["expiresAt"] as Date) > now else { return nil }
            try db.execute(sql: "UPDATE emailChallenge SET attempts=attempts+1 WHERE id=?", arguments: [id])
            let expected: Data = row["codeHash"]
            guard HMAC<SHA256>.isValidAuthenticationCode(expected, authenticating: Data((id+":"+code).utf8), using: key) else { return nil }
            let email: String = row["email"]
            var account = try HostUser.filter(Column("email") == email).fetchOne(db)
            guard account?.disabled != true else { return nil }
            if account == nil {
                let pending:String=row["name"]
                let verifiedName=(name ?? pending).trimmingCharacters(in:.whitespacesAndNewlines)
                guard !verifiedName.isEmpty,verifiedName.count<=160,
                      !verifiedName.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}) else {throw HostAccountError.invalidProfile}
                let created = HostUser(id: UUID().uuidString, name: verifiedName, email: email, phone: nil, verifiedAt: now, disabled: false)
                try created.insert(db); account = created
            }
            if var existing = account, !existing.emailVerified {
                existing.emailVerified = true
                try existing.update(db)
                account = existing
            }
            try db.execute(sql: "UPDATE emailChallenge SET consumed=1 WHERE id=?", arguments: [id])
            return account
        }
        guard let user else { throw HostAccountError.invalidCode }
        return user
    }
    /// Manual-approval pilot: a claimed email is explicitly marked unverified.
    /// No session, project access or owner privilege is granted by registration.
    @discardableResult
    func registerPassword(name rawName: String, email rawEmail: String, password: String, peer: String, now: Date) throws -> HostUser {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let email = Self.normalizeEmail(rawEmail), !name.isEmpty, name.count <= 160,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw HostAccountError.invalidProfile }
        guard password.count >= 8, password.utf8.count <= 1024 else { throw HostAccountError.weakPassword }
        try db.write { db in
            try db.execute(sql: "DELETE FROM passwordAttempt WHERE createdAt<?", arguments: [now.addingTimeInterval(-900)])
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passwordAttempt WHERE email=? OR peer=?", arguments: [email,GrantStore.hash(peer)]) ?? 0
            guard count < 10 else { throw HostAccountError.throttled }
            try db.execute(sql: "INSERT INTO passwordAttempt VALUES(?,?,?)", arguments: [email,GrantStore.hash(peer),now])
            guard try HostUser.filter(Column("email") == email).fetchOne(db) == nil else { throw HostAccountError.accountExists }
        }
        let salt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let hash = try Self.passwordHash(password, salt: salt, rounds: 600_000)
        return try db.write { db in
            guard try HostUser.filter(Column("email") == email).fetchOne(db) == nil else { throw HostAccountError.accountExists }
            let user = HostUser(id: UUID().uuidString,name:name,email:email,phone:nil,verifiedAt:now,disabled:false,emailVerified:false)
            try user.insert(db)
            try db.execute(sql: "INSERT INTO accountPassword VALUES(?,?,?,?)", arguments: [user.id,salt,hash,600_000])
            return user
        }
    }

    func issuePasswordReset(userID: String, now: Date = Date()) throws -> String {
        guard try user(userID) != nil else { throw HostAccountError.forbidden }
        let code = Data((0..<24).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try db.write { db in
            try db.execute(sql: "UPDATE hostPasswordReset SET consumed=1 WHERE userID=?", arguments: [userID])
            try db.execute(sql: "INSERT INTO hostPasswordReset(tokenHash,userID,expiresAt) VALUES(?,?,?)", arguments: [GrantStore.hash(code),userID,now.addingTimeInterval(300)])
        }
        return code
    }

    func resetPassword(email rawEmail: String, code: String, password: String, now: Date) throws -> HostUser {
        guard let email = Self.normalizeEmail(rawEmail), code.utf8.count >= 24, code.utf8.count <= 128 else { throw HostAccountError.invalidCode }
        guard password.count >= 8, password.utf8.count <= 1024 else { throw HostAccountError.weakPassword }
        let hash = GrantStore.hash(code)
        let target: String? = try db.read { db in
            try String.fetchOne(db, sql: "SELECT userID FROM hostPasswordReset JOIN hostUser ON userID=hostUser.id WHERE tokenHash=? AND consumed=0 AND expiresAt>? AND email=? AND disabled=0 AND approvedAt IS NOT NULL",arguments: [hash,now,email])
        }
        guard let target else { throw HostAccountError.invalidCode }
        let salt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let passwordHash = try Self.passwordHash(password,salt:salt,rounds:600_000)
        try db.write { db in
            let valid = try Int.fetchOne(db,sql:"SELECT COUNT(*) FROM hostPasswordReset JOIN hostUser ON userID=hostUser.id WHERE tokenHash=? AND consumed=0 AND expiresAt>? AND disabled=0 AND approvedAt IS NOT NULL",arguments:[hash,now]) ?? 0
            guard valid == 1 else { throw HostAccountError.invalidCode }
            try db.execute(sql:"UPDATE hostPasswordReset SET consumed=1 WHERE tokenHash=?",arguments:[hash])
            try db.execute(sql:"INSERT INTO accountPassword VALUES(?,?,?,?) ON CONFLICT(userID) DO UPDATE SET salt=excluded.salt,hash=excluded.hash,rounds=excluded.rounds",arguments:[target,salt,passwordHash,600_000])
            try db.execute(sql:"DELETE FROM passwordAttempt WHERE email=?",arguments:[email])
        }
        guard let account = try user(target) else { throw HostAccountError.forbidden }
        return account
    }

    /// Only a just-verified email challenge can set or reset a password.
    func setPassword(_ password: String, userID: String) throws {
        guard password.count >= 8, password.utf8.count <= 1024 else { throw HostAccountError.weakPassword }
        let salt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let hash = try Self.passwordHash(password, salt: salt, rounds: 600_000)
        try db.write { db in
            try db.execute(sql: "INSERT INTO accountPassword VALUES(?,?,?,?) ON CONFLICT(userID) DO UPDATE SET salt=excluded.salt,hash=excluded.hash,rounds=excluded.rounds",
                           arguments: [userID,salt,hash,600_000])
        }
    }

    private static func passwordHash(_ password: String, salt: Data, rounds: UInt32) throws -> Data {
        var result = [UInt8](repeating: 0, count: 32)
        let secret = Array(password.utf8)
        let status = secret.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBytes.baseAddress!.assumingMemoryBound(to: Int8.self), secret.count,
                    saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &result, result.count)
            }
        }
        guard status == kCCSuccess else { throw HostAccountError.unavailable }
        return Data(result)
    }

    func passwordLogin(email rawEmail: String, password: String, peer: String, now: Date) throws -> HostUser {
        guard let email = Self.normalizeEmail(rawEmail), !password.isEmpty, password.utf8.count <= 1024 else { throw HostAccountError.invalidCredentials }
        let peerHash = GrantStore.hash(peer)
        // Persist attempts before doing expensive hashing; limits survive host restarts.
        let row: Row? = try db.write { db in
            try db.execute(sql: "DELETE FROM passwordAttempt WHERE createdAt<?", arguments: [now.addingTimeInterval(-900)])
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passwordAttempt WHERE email=? OR peer=?", arguments: [email,peerHash]) ?? 0
            guard count < 10 else { throw HostAccountError.throttled }
            try db.execute(sql: "INSERT INTO passwordAttempt VALUES(?,?,?)", arguments: [email,peerHash,now])
            return try Row.fetchOne(db, sql: "SELECT accountPassword.* FROM accountPassword JOIN hostUser ON userID=hostUser.id WHERE email=?", arguments: [email])
        }
        let salt: Data = row?["salt"] ?? Data(repeating: 0, count: 32)
        let expected: Data = row?["hash"] ?? Data(repeating: 0, count: 32)
        let rounds: Int = row?["rounds"] ?? 600_000
        let actual = try Self.passwordHash(password, salt: salt, rounds: UInt32(rounds))
        var mismatch: UInt8 = 0
        for (a,b) in zip(actual,expected) { mismatch |= a ^ b }
        guard mismatch == 0, actual.count == expected.count, let row,
              let account = try db.read({ try HostUser.fetchOne($0,key: row["userID"] as String) }), !account.disabled else {
            throw HostAccountError.invalidCredentials
        }
        guard account.approvedAt != nil else { throw HostAccountError.pendingApproval }
        try db.write { db in
            try db.execute(sql: "DELETE FROM passwordAttempt WHERE email=? AND peer=?", arguments: [email,peerHash])
        }
        return account
    }

    public func user(_ id: String) throws -> HostUser? {
        try db.read { try HostUser.filter(Column("id") == id && Column("disabled") == false && Column("approvedAt") != nil).fetchOne($0) }
    }

    func disable(_ id: String) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE hostUser SET disabled=1 WHERE id=?", arguments: [id])
        }
    }

    func usersForAdministration() throws -> [HostUser] {
        try db.read { try HostUser.filter(Column("disabled") == false).order(sql: "approvedAt IS NOT NULL, name COLLATE NOCASE, id").fetchAll($0) }
    }

    func sourceRoots(for id: String) throws -> [String] {
        try db.read { try String.fetchAll($0, sql: "SELECT path FROM accountSourceRoot WHERE userID=? ORDER BY path", arguments: [id]) }
    }

    /// Adds source access without disturbing previously approved folders.
    func approve(_ id: String, adding roots: [String] = [], now: Date = Date()) throws {
        try db.write { db in
            guard let user = try HostUser.fetchOne(db, key: id), !user.disabled else { throw HostAccountError.forbidden }
            try db.execute(sql: "UPDATE hostUser SET approvedAt=COALESCE(approvedAt,?) WHERE id=?", arguments: [now,id])
            for root in Set(roots) {
                try db.execute(sql: "INSERT INTO accountSourceRoot(userID,path) VALUES(?,?) ON CONFLICT DO NOTHING", arguments: [id,root])
            }
        }
    }
    public func role(userID: String, projectID: String) throws -> String? {
        try db.read { try String.fetchOne($0, sql: "SELECT role FROM accountProject WHERE projectID=? AND userID=?", arguments: [projectID,userID]) }
    }
    struct ProjectMembership {
        let id, role: String
        var canEdit: Bool { role == "owner" || role == "editor" }
    }

    func membership(userID: String, projectID: String) throws -> ProjectMembership? {
        try db.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT membershipID,role FROM accountProject JOIN accountProjectMembership USING(projectID,userID)
                WHERE projectID=? AND userID=?
                """, arguments: [projectID, userID]) else { return nil }
            return ProjectMembership(id: row["membershipID"], role: row["role"])
        }
    }
    public func projectHasOwner(_ projectID: String) throws -> Bool {
        try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM accountProject WHERE projectID=? AND role='owner'", arguments: [projectID]) != 0 }
    }
    public func projectIDs(userID: String) throws -> Set<String> {
        try db.read { Set(try String.fetchAll($0, sql: "SELECT projectID FROM accountProject WHERE userID=?", arguments: [userID])) }
    }
    public func assignOwner(userID: String, projectID: String) throws {
        guard try user(userID) != nil else { throw HostAccountError.forbidden }
        try db.write { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accountProject WHERE projectID=? AND role='owner'", arguments: [projectID]) == 0 else { throw HostAccountError.forbidden }
            try db.execute(sql: "INSERT INTO accountProject VALUES (?,?,'owner')", arguments: [projectID,userID])
        }
    }
    public func invite(projectID: String, by userID: String, email rawEmail: String, role: String, now: Date = Date()) throws -> String {
        guard try self.role(userID: userID, projectID: projectID) == "owner",
              let email = Self.normalizeEmail(rawEmail), ["viewer","editor"].contains(role) else { throw HostAccountError.forbidden }
        let token = GrantStore.makeToken()
        try db.write { try $0.execute(sql: "INSERT INTO accountInvite VALUES (?,?,?,?,?,0)",
                                      arguments: [GrantStore.hash(token),projectID,email,role,now.addingTimeInterval(7*86400)]) }
        return token
    }
    public func accept(invite token: String, userID: String, now: Date = Date()) throws -> String {
        guard let user = try user(userID) else { throw HostAccountError.forbidden }
        return try db.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM accountInvite WHERE tokenHash=?", arguments: [GrantStore.hash(token)]),
                  !(row["used"] as Bool), (row["expiresAt"] as Date) > now, (row["email"] as String) == user.email else { throw HostAccountError.forbidden }
            let project: String = row["projectID"], role: String = row["role"]
            try db.execute(sql: "INSERT INTO accountProject VALUES (?,?,?) ON CONFLICT(projectID,userID) DO NOTHING", arguments: [project,userID,role])
            try db.execute(sql: "UPDATE accountInvite SET used=1 WHERE tokenHash=?", arguments: [GrantStore.hash(token)])
            return project
        }
    }
    public struct Member: Codable, Sendable { public let id,name,email,role:String }
    public func members(projectID:String) throws -> [Member] {
        try db.read { db in
            try Row.fetchAll(db,sql:"SELECT u.id,u.name,u.email,m.role FROM accountProject m JOIN hostUser u ON m.userID=u.id WHERE m.projectID=? AND m.role!='owner'",arguments:[projectID]).map {
                Member(id:$0["id"],name:$0["name"],email:$0["email"],role:$0["role"])
            }
        }
    }
    public func revoke(projectID: String, by ownerID: String, memberID: String) throws {
        guard ownerID != memberID, try role(userID: ownerID,projectID: projectID) == "owner" else { throw HostAccountError.forbidden }
        try db.write { db in
            let email=try String.fetchOne(db,sql:"SELECT email FROM hostUser WHERE id=?",arguments:[memberID])
            try db.execute(sql:"DELETE FROM accountProject WHERE projectID=? AND userID=?",arguments:[projectID,memberID])
            if let email {try db.execute(sql:"UPDATE accountInvite SET used=1 WHERE projectID=? AND email=?",arguments:[projectID,email])}
        }
    }
}
#endif
