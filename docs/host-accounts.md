# Host-managed S.A.M. accounts

## User workflow

1. Open the host's HTTPS address in a browser and register with name and email.
2. Enter the single-use six-digit email code. It expires after 10 minutes; five wrong attempts
   exhaust a challenge. Resending invalidates the earlier code. Requests are rate limited.
3. The host administrator opens **Manage Users** in the sidebar and approves the verified user. The user signs in with a fresh email code and can download the desktop client with StradaXR Ingest from `/v1/downloads/desktop`.
4. Install the client, enter the host's HTTPS origin, and sign into the same account.
5. Create private projects or accept invitations addressed to that verified email. Another
   user's project list, metadata, original media and proxies are unavailable without membership.

Phone numbers have a nullable schema field but are not collected or required. This is email
possession as a single factor, not password plus email or two-factor authentication.

## Owner setup

On the host, use S.A.M. > Settings > Accounts. Configure an approved SMTP sender and its credential
(the credential is stored in macOS Keychain), and set the owner's email. Choose **Send Test Email**
and confirm the setup message arrived before selecting **Enable Individual Sign-In**. After verification,
that email claims pre-account studio projects. Registration by any other address cannot claim
them. Set the HTTPS address in Remote Sharing before inviting clients.

For a LAN-only deployment by IPv4 address, select **Directly to this Mac** and save the address
with its port, such as `192.168.1.20:8443`. Enter `https://192.168.1.20:8443` in the client.
Keep the listener restricted to the intended network at the network perimeter. The host generates
a self-signed certificate for the IP address. Verify its SHA-256 fingerprint with the host
administrator and trust that certificate for SSL at the exact IP in the workstation's Keychain.
Repeat the trust setup if the address or certificate changes. Connecting over HTTPS and verifying
an individual account are separate steps.

The installer lives in `<existing library>/Distribution/S.A.M-Client.pkg`, outside the web assets.
The endpoint requires an approved account session. A copied installer still needs a host login;
downloading or installing the client does not grant owner access or create a separate catalogue.

For an existing client, **Download Host Update…** in the app menu uses the same verified
HTTPS session. It saves the Apple-notarized StradaXR installer in Downloads after checking
its signature. Open the installer after quitting the client. Publish a new installer to the
host’s Distribution folder to make that update available to signed-in users.

`scripts/package-client.sh` reproduces the client package. Set `SAM_SIGN_IDENTITY` and
`SAM_INSTALLER_IDENTITY` to the Developer ID identities, and set `SAM_NOTARY_PROFILE` to the
saved Apple notarization profile before building a package for distribution. Signing the
contained application and packaging were checked locally. Installation on another physical
Mac remains a deployment check.

Microsoft 365 mailbox passwords are not an approved substitute for modern authentication.
Use an administrator-approved SMTP relay with this transport, or add a provider-specific OAuth
transport. Provider OAuth integration is not implemented. For Google or other providers, use only
the provider's approved app/relay credential. Do not paste secrets into chat.

## Isolation and trust boundaries

The host owns the account store, session tokens and project membership database. Codes are stored
as HMACs under a separate host key; session and invitation tokens are stored as hashes. Account
requests use bounded JSON bodies rather than URLs. Cookies are HttpOnly and SameSite=Strict, and
public listeners set Secure. Logout revokes the session. Membership is checked on server routes,
including media requests, and revoking membership also invalidates outstanding invitations for
that email and project. Owners invite viewers or editors; invitations cannot promote an owner.

New accounts cannot browse arbitrary host filesystem paths. Host storage approval remains an
administrator action. Owning a project does not confer permission to read other users' folders.
The normal host user can manage storage after verifying the configured owner email. Host-level
controls remain in the host application; the distributed client has no such controls.

Account mode is explicitly configured. If required account configuration later fails, the API
fails closed and does not fall back to a shared studio session. Before rollout, pre-existing
invite-only operation remains available until the owner enables the new account mode.

## Verification and remaining setup

Focused tests cover code expiry, reuse, attempt limits, delivery failure, account persistence,
private project creation/lists, denied cross-account metadata, email-bound invitations, immediate
revocation for later requests, verified installer gating, logout, and HTTP body/pipelining limits.
An opt-in test-only host exercises browser and native client registration without real email.
Production catalogues and media are not used in those tests.

Live delivery, the public HTTPS host address, package notarization and a second-machine install
still need configuration/validation. Account settings are shipped disabled until the sender is
configured. No production bypass code is supplied.

References:
- https://curl.se/docs/manpage.html (SMTP TLS and stdin configuration)
- https://learn.microsoft.com/en-us/exchange/clients-and-mobile-in-exchange-online/authenticated-client-smtp-submission
- https://learn.microsoft.com/en-us/exchange/mail-flow-best-practices/how-to-set-up-a-multifunction-device-or-application-to-send-email-using-microsoft-365-or-office-365


## Project ingest

A project owner opens **Ingest → Connect Ingest → Open StradaXR Ingest** from the shared project sidebar.
The native worker can read sources on its own Mac and attached iPhones. The host issues a single-use
project link valid for two minutes. Worker requests recheck the originating login and project ownership.
A client never needs the NEXIS cache credential. The default leaves file originals on their workstation.
For an iPhone, select a mounted original library. Verified copies use a project-specific folder under
`SAM Originals` on XR or XRTERRA-NAS.

The host requires the private `/Volumes/SAM_CACHE` workspace to be mounted. Source manifests and verified
proxies are stored there under the project ID. The authoritative project database uses the host's existing
catalogue and recovery configuration. Ingest supports metadata-only registration for stills and formats
the native encoder cannot render. Reopen the project on another Mac to review published proxies.
