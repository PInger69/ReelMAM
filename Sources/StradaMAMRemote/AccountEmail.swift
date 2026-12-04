#if os(macOS)
import Foundation

/// SMTP credentials stay on the host. This transport requires TLS, including for private relays.
public struct AccountSMTPSettings: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var username: String
    public var sender: String
    public var implicitTLS: Bool
    public var credentialReference: String?
    public init(host: String, port: Int = 465, username: String, sender: String, implicitTLS: Bool = true) {
        self.host=host;self.port=port;self.username=username;self.sender=sender;self.implicitTLS=implicitTLS
    }
    public var valid: Bool {
        !host.isEmpty && host.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46].contains($0) }
            && (1...65535).contains(port) && HostAccountStore.normalizeEmail(sender) != nil
            && !username.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    public func sendCode(name: String, email: String, code: String, password: String) throws {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) })
        else { throw HostAccountError.unavailable }
        let body = "Your S.A.M. code is \(code).\r\n\r\nIt expires in 10 minutes and works once. Do not share it.\r\nIf you did not request this code, you can ignore this email.\r\n"
        try send(email: email, subject: "Your S.A.M. sign-in code", body: body, password: password)
    }

    /// The studio owner explicitly runs this test before enabling email sign-in.
    public func sendDeliveryTest(to email: String, password: String) throws {
        let body = "S.A.M. Studio Host sent this test while checking email delivery.\r\n\r\nReturn to Accounts settings on the host to continue setup.\r\n"
        try send(email: email, subject: "S.A.M. email delivery test", body: body, password: password)
    }

    private func send(email: String, subject: String, body: String, password: String) throws {
        guard valid, let fromAddress = HostAccountStore.normalizeEmail(sender),
              let recipient = HostAccountStore.normalizeEmail(email),
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw HostAccountError.unavailable }
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("sam-email-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? FileManager.default.removeItem(at:directory)}
        let message=directory.appendingPathComponent("message.eml")
        let text = "From: S.A.M. <\(fromAddress)>\r\nTo: <\(recipient)>\r\nSubject: \(subject)\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n" + body
        try Data(text.utf8).write(to:message,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:message.path)
        func quote(_ value:String)->String {"\""+value.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"")+"\""}
        var config="url = "+quote("\(implicitTLS ? "smtps" : "smtp")://\(host):\(port)")+"\nssl-reqd\n"
        if !username.isEmpty {config += "user = "+quote(username+":"+password)+"\n"}
        config += "mail-from = "+quote(fromAddress)+"\nmail-rcpt = "+quote(recipient)+"\nupload-file = "+quote(message.path)+"\nmax-time = 25\nconnect-timeout = 10\nsilent\nshow-error\n"
        let process=Process(),input=Pipe(),errors=Pipe()
        process.executableURL=URL(fileURLWithPath:"/usr/bin/curl")
        // Ignore the user's curl configuration and send credentials over stdin.
        process.arguments = ["--disable", "--config", "-"]
        process.standardInput=input;process.standardOutput=FileHandle.nullDevice;process.standardError=errors
        try process.run()
        try input.fileHandleForWriting.write(contentsOf:Data(config.utf8));try input.fileHandleForWriting.close()
        _=errors.fileHandleForReading.readDataToEndOfFile();process.waitUntilExit()
        guard process.terminationStatus==0 else {throw HostAccountError.unavailable}
    }
}
#endif
