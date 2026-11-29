import StradaMAMRemote
import SwiftUI

struct AccountSettingsView: View {
    @Environment(RemoteSharingModel.self) private var remote
    @State private var host=""
    @State private var port=465
    @State private var username=""
    @State private var sender=""
    @State private var password=""
    @State private var owner=""
    @State private var implicitTLS=true
    @State private var applying=false
    var body: some View {
        Form {
            Section("Host-managed accounts") {
                Text("Users register with name and email, verify a one-time email code and await your approval before downloading the client and StradaXR Ingest. Projects stay private unless their owner invites another verified user. Phone numbers are reserved for a later phase.")
                TextField("Your owner email",text:$owner)
                Text("After you verify this email, existing studio projects are assigned to your account. Other users never inherit them.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Email code delivery · SMTP relay") {
                TextField("SMTP server",text:$host)
                TextField("Port",value:$port,format:.number)
                Toggle("Implicit TLS (usually port 465)",isOn:$implicitTLS)
                Text("Turn this off for required STARTTLS, usually port 587. TLS is always required.").font(.caption).foregroundStyle(.secondary)
                TextField("Sender email",text:$sender)
                TextField("SMTP username (blank for an approved relay)",text:$username)
                SecureField("Mail-server credential",text:$password)
                Text("Credentials are kept in this Mac's Keychain. Use your provider's approved SMTP relay or app credential. Microsoft 365 may require an administrator-approved relay; ordinary mailbox passwords may not work.").font(.caption).foregroundStyle(.secondary)
            }
            Button(applying ? "Applying…":"Enable Individual Sign-In") {
                applying=true
                Task {
                    await remote.applyAccounts(smtp:AccountSMTPSettings(host:host.trimmingCharacters(in:.whitespacesAndNewlines),port:port,username:username,sender:sender,implicitTLS:implicitTLS),password:password,ownerEmail:owner)
                    password="";applying=false
                }
            }.disabled(applying)
            Text(remote.accountConfigurationMessage).font(.callout)
            Text("The downloadable client is stored on the host under the library's Distribution folder. Only approved accounts can download it and open their projects.").font(.caption).foregroundStyle(.secondary)
        }.formStyle(.grouped).padding(20).onAppear {
            owner=UserDefaults.standard.string(forKey:"samAccountOwnerEmail") ?? ""
            if let data=UserDefaults.standard.data(forKey:"samSMTPSettings"),let smtp=try? JSONDecoder().decode(AccountSMTPSettings.self,from:data) {
                host=smtp.host;port=smtp.port;username=smtp.username;sender=smtp.sender;implicitTLS=smtp.implicitTLS
            }
        }
    }
}
