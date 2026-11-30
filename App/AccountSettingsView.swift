import StradaMAMRemote
import SwiftUI

struct AccountSettingsView: View {
    @Environment(RemoteSharingModel.self) private var remote
    @State private var host = ""
    @State private var port = 465
    @State private var username = ""
    @State private var sender = ""
    @State private var password = ""
    @State private var owner = ""
    @State private var implicitTLS = true
    @State private var applying = false
    @State private var testAccepted = false
    @State private var receivedTest = false

    private var smtp: AccountSMTPSettings {
        AccountSMTPSettings(host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: port,
                            username: username, sender: sender, implicitTLS: implicitTLS)
    }

    private var working: Bool { remote.testingAccountMail || applying }

    var body: some View {
        Form {
            Section("Host-managed accounts") {
                Text(remote.accountConfigurationMessage)
                TextField("Studio owner email", text: $owner)
                Text("Sign in with this verified email to administer users and claim studio projects that have no owner.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(working)

            Section("Email code delivery · SMTP relay") {
                TextField("SMTP server", text: $host)
                TextField("Port", value: $port, format: .number)
                Toggle("Implicit TLS (usually port 465)", isOn: $implicitTLS)
                Text("Turn off Implicit TLS to use STARTTLS, usually on port 587.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Sender email", text: $sender)
                TextField("SMTP username (blank for an approved relay)", text: $username)
                SecureField("Mail-server credential", text: $password)
                Text("Use your provider's approved relay or app credential. Saved credentials stay in this Mac's Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(working)

            Section("Test and enable") {
                Button(remote.testingAccountMail ? "Sending Test Email…" : "Send Test Email") {
                    testAccepted = false
                    receivedTest = false
                    Task {
                        testAccepted = await remote.testAccountMail(smtp: smtp, password: password, ownerEmail: owner)
                    }
                }
                .disabled(working)
                if let message = remote.accountMailMessage {
                    Text(message).font(.callout)
                }
                if testAccepted {
                    Toggle("The test email arrived", isOn: $receivedTest)
                        .disabled(working)
                }
                Button(applying ? "Saving…" : remote.accountSignInConfigured ? "Save Sign-In Settings" : "Enable Individual Sign-In") {
                    applying = true
                    Task {
                        if await remote.applyAccounts(smtp: smtp, password: password, ownerEmail: owner) {
                            password = ""
                            testAccepted = false
                            receivedTest = false
                        }
                        applying = false
                    }
                }
                .disabled(working || !testAccepted || !receivedTest)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .onChange(of: smtp) { _, _ in resetTest() }
        .onChange(of: owner) { _, _ in resetTest() }
        .onChange(of: password) { _, _ in resetTest() }
        .onAppear {
            owner = UserDefaults.standard.string(forKey: "samAccountOwnerEmail") ?? ""
            if let data = UserDefaults.standard.data(forKey: "samSMTPSettings"),
               let saved = try? JSONDecoder().decode(AccountSMTPSettings.self, from: data) {
                host = saved.host
                port = saved.port
                username = saved.username
                sender = saved.sender
                implicitTLS = saved.implicitTLS
            }
        }
    }

    private func resetTest() {
        testAccepted = false
        receivedTest = false
        remote.clearAccountMailTest()
    }
}
