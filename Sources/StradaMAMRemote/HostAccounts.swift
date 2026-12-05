#if os(macOS)
import CryptoKit
import Foundation
import GRDB

public struct HostUser: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "hostUser"
    public let id, name, email: String
    public var phone: String?
    public let verifiedAt: Date
    public var disabled: Bool
    public var approvedAt: Date? = nil
}

public enum HostAccountError: Error, LocalizedError, Equatable {
    case invalidProfile, throttled, invalidCode, unavailable, forbidden
    public var errorDescription: String? {
        switch self {
        case .invalidProfile: return "Enter your name and a valid email address."
        case .throttled: return "Please wait before requesting another sign-in code."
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
                CREATE TABLE IF NOT EXISTS accountSourceRoot (
                    userID TEXT NOT NULL REFERENCES hostUser(id), path TEXT NOT NULL,
                    PRIMARY KEY(userID,path));
                """)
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
            try db.execute(sql: "UPDATE emailChallenge SET consumed=1 WHERE id=?", arguments: [id])
            return account
        }
        guard let user else { throw HostAccountError.invalidCode }
        return user
    }
    public func user(_ id: String) throws -> HostUser? {
        try db.read { try HostUser.filter(Column("id") == id && Column("disabled") == false && Column("approvedAt") != nil).fetchOne($0) }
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
