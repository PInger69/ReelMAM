# Studio client rollout — 30 November 2026

This deployment follows the user's new studio-wide access requirement. It supersedes the older
per-project invitation workflow described in `host-accounts.md` for this studio configuration.

## User flow

1. Install S.A.M. Client. It opens SAM HOST Prime directly; there is no host to enter.
2. Choose Create an account; enter name, email and a password of at least 8 characters.
3. Submit registration. This LAN pilot does not send an email code; the claimed address is marked unverified.
4. The host administrator checks the person’s identity and approves the account in Manage Users.
5. Sign in with email and password. All existing and future studio projects appear automatically.
6. Browse and review footage. Changes are saved to the studio host (SAM HOST M1 at the time; now SAM HOST Prime).

When a tested email sender is configured, existing email-code accounts can use Forgot password to establish
their password. Email recovery verifies mailbox ownership and revokes older sessions. Without a sender,
password recovery requires administrator assistance and is not self-service in this pilot.
The host owner is the locally configured administrator address. Initial approval of that already-registered address can be done
by the authenticated host OS administrator using scripts/sam-approve-owner.py; the script refuses other
addresses, creates no account and never sets a password. Public registration cannot bootstrap an owner.
Passwords use salted PBKDF2-HMAC-SHA256 (600,000 iterations), never reversible storage.
Authentication attempts are bounded by account and peer over a rolling 15-minute window.
The application retains the existing authenticated HttpOnly session system.

Studio-wide access is explicitly enabled by the host application. Underlying library users default to
per-project membership, preserving other deployments and project access isolation tests. Existing explicit
project roles take precedence over inherited studio editor access. Only owners manage project settings.
Use Manage Users > Disable account to end studio access; removing an individual invitation does not
remove inherited access. Accounts cannot disable their own host administrator identity.

## Compact review and local storage

Both LAN and remote video review request `profile=compact-v1`. SAM HOST renders a replaceable H.264 MP4
from an authorized registered proxy, or from an explicitly authorized original/daily fallback. The profile
limits picture to 1280 x 720, preserves frame cadence, uses constrained CRF 30 with a 0.6 Mb/s maximum
video rate, a key frame every two seconds and 64 kb/s stereo AAC: allow about 0.3 GB per hour. Four
existing review copies re-encoded at these settings averaged 0.62 Mb/s (0.28 GB per hour). The host also
makes these copies for the whole library in the background, keeping up to 200 GB of them and stopping
while its disk has less than 50 GB free.
This is a review derivative, not the editorial/finishing proxy. The Download Proxy action and Resolve
interchange retain the registered editorial proxy and source revision.

The host prepares compact copies once and reuses them for subsequent clients. Keys include project,
asset, source revision, proxy validator and profile version. Before serving cached bytes, routes recheck
account and project access and source identity. Byte ranges remain supported. Compact reviews have their own
200 GB allowance; other browser previews keep the 8 GiB policy. Until a clip's compact review exists, the
verified proxy streams while it is made. FFmpeg is required on SAM HOST for this profile.

The browser and embedded desktop WebKit use the same Cache Storage implementation, with separate
origin and account namespaces. Metadata that users read is snapshotted locally; no host database is
copied. Compact video playback populates the local cache, and Local copies can download a whole
project's metadata and compact video reviews in advance. The default client limit is 20 GiB, adjustable
from 1 to 200 GiB; oldest entries are evicted when it fills. Browser/OS quotas can impose a lower limit
or reclaim data. Proxies larger than the configured limit are streamed rather than saved. Audio-only
assets are not included in the video-review prefetch in this first implementation.

Each local playback rechecks host authorization and the current ETag. Changed media is downloaded again.
Sign-out clears local copies, and sign-in removes other-account namespaces. This is connected review
with local media reuse; disconnected sign-in, offline browsing/editing and conflict synchronization are
not implemented. Already delivered media cannot be recalled from a user's independent copies.

## LAN-first deployment

SAM HOST Prime at `https://10.1.0.113:8443` is the studio host. The LAN client opens it directly: there is
no host to enter. Prime uses a self-signed certificate covering IP 10.1.0.113 and DNS localhost, and the
client pins that one certificate for that address (PinnedHost in AppShared/StudioWebView.swift), so a Mac
needs no trust setup. Every other address and certificate gets normal TLS checks; never accept arbitrary
certificates. The certificate expires on 4 December 2027: replacing it needs a client build carrying the new
fingerprint. In self-signed mode the host also makes a new certificate if its public host is set to a name the
current one does not cover, or on a restart after expiry, so leave that setting alone until the client is
ready. Browsers do not use the pin and need their own narrowly scoped trust, after verifying the
fingerprint on Prime. Verify account sign-in, studio project listing, compact encoding, local playback,
account disable and source identity on a test project before broader use.

Builds are 0.3.0: Client build 3, Studio Host build 39. They are local development candidates and need
Developer ID signing and notarization before general distribution. Keep existing bundle IDs and catalog
locations. Stage and back up the installed host application; check scans, proxy jobs, ingest and mirror
activity before replacing/restarting it. Never copy a live catalog or interrupt an active transfer.

## Browser access by name (planned)

Browsers cannot use the client's certificate pin, so they need a name that resolves to SAM HOST Prime and a
certificate they already trust. Target: `sam.stradaxr.com`, which does not currently resolve. Authoritative
DNS is at Wix (ns8.wixdns.net and ns9.wixdns.net) and can stay there.

1. Studio DNS: the LAN resolver answers `sam.stradaxr.com` with 10.1.0.113. Give Prime a fixed address.
2. Public DNS: add a `sam` A record for the confirmed studio public address. Do not publish a guessed one.
3. Certificate: the host already requests and renews Let's Encrypt certificates (PublicCertificate). The
   check is HTTP on port 80, so the router must forward public port 80 to Prime for issue and renewal. That
   port serves only the challenge and a redirect. A DNS-based check would avoid it but is not implemented.
4. Client first: the host serves one certificate. Switching Prime to the public certificate breaks LAN
   clients that pin the self-signed one at 10.1.0.113. Before the switch, either ship a client that opens
   `https://sam.stradaxr.com:8443`, or make the host answer the IP address with the old certificate and the
   name with the public one.
5. Verify in a LAN browser: certificate, sign-in, playback, downloads.
6. Access from outside the studio is a separate decision: it means exposing sign-in and registration to the
   internet through port 8443 or a reverse proxy.

Leave the root website and existing mail records intact.

Cloudflare DNS is an independent choice from CDN/content caching. DNS migration alone will not accelerate
media transfers. Evaluate remote proxy delivery against actual studio upload bandwidth and media-specific
service terms before selecting a CDN or tunnel. Keep authenticated APIs and private media out of a public
shared cache. No Wix DNS records, public routes or VPN configuration have been changed.

References:
- https://support.wix.com/en/article/connecting-a-subdomain-to-an-external-resource
- https://developers.cloudflare.com/dns/proxy-status/
- https://www.cloudflare.com/service-specific-terms-application-services/
- https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html

## Earlier SAM HOST M1 installation (history; M1 is being retired)

This section records what was verified on M1 before Prime replaced it. SAM HOST M1 ran Studio Host 0.3.0 build 39. The missing-cache-entry fix is deployed and the
Local copies screen is verified on the Air. Previous applications and account settings remain under
`~/Library/Application Support/StradaXR MAM/Deployment/`; the latest rollback copy is
`20261130-build39/Previous-SAM-build38.app`. The host's user approved certificate access in macOS
Keychain. The HTTPS listener was healthy at 10.1.0.149:8443.
The MacBook Air had S.A.M. Client 0.3.0 build 3 installed in /Applications, pointed at
`https://10.1.0.149:8443`.
The owner account was created by the user and approved as the configured host owner.
Its password was entered locally by the user and was not supplied to the agent.

Validation before live account testing: 26 Swift tests across account authentication, manual approval,
project access, Resolve pairing, browser playback and compact encoding passed; five JavaScript cache
tests passed. The native Client and browser both downloaded and played a disposable locally cached
proxy; compact encoding tests verified picture size, duration, original preservation and revision isolation.
Live project playback results are recorded separately in the deployment test report.

Password reset for the configured owner can be initiated by the authenticated host OS administrator
using `scripts/sam-issue-owner-password-reset.py`. The code expires in five minutes, is single use, and
only resets the designated approved account. The user enters the new password locally. Reset revokes
older sessions and signs the user in; it does not provide a shared login or a reusable bypass code.
The Air administrator successfully completed this reset and signed in to the live host.
Successful password sign-ins clear their failure counters, and failed authentication now displays the
server's actual error instead of an empty generic authentication exception.

Observed production review samples on the LAN:
- A 15.58-second compact review is 1,340,800 bytes (H.264, 960 x 720, AAC), about 0.69 Mb/s total.
- A 177.83-second compact review is 22,611,433 bytes, about 1.02 Mb/s total; the installed Client lists
  the corresponding editorial proxy at about 229 MB, a reduction of roughly ten times.
- Native playback used a blob:https://10.1.0.149:8443 URL, confirming use of the downloaded local copy.

The live Local copies screen exposed a missing Cache Storage entry during enumeration. Build 39 filters
entries that no longer resolve, and the JavaScript regression test simulates eviction between keys and match.
Local development builds can trigger a certificate-password Keychain approval on SAM HOST after replacement;
this is not the S.A.M. account password. A signed distribution build needs a stable Developer ID identity.

Final installed-Air checks passed: administrator account and all four projects visible; real compact review
played from a local blob URL; repaired Local copies screen showed 24 MB before restart; full Client quit
and reopen retained the administrator session and showed 34 MB of cached metadata/reviews after additional
viewing. This validates persistence across a normal restart, not fully disconnected use. Public DNS and
remote internet access remain a later phase.

The temporary agent deployment SSH key was removed from the host and its task key files were deleted on the Air after verification. Other pre-existing/authorized SSH keys were retained.
