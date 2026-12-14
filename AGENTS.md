# S.A.M. desktop/browser parity mandate

The user requires browser S.A.M. changes to appear in desktop S.A.M. and vice versa.

- S.A.M. is the user-facing desktop name. Retain the existing bundle identifier and catalogue locations so upgrades preserve data.
- The main desktop workspace embeds the same locally served web application, routes and APIs used by browser S.A.M. Do not duplicate project, clip, search, review or sequence workflows in a separate native implementation.
- Implement workspace features in the shared web application and server so both surfaces receive the same behavior. Use native views for host administration, OS integration and diagnostics.
- Both surfaces use one running host and authoritative catalogue. Do not create a separate desktop database or copy a live SQLite database.
- Verify workspace changes in a browser and the embedded desktop WebKit view. Keep authentication, downloads, folder picking, playback and source recall working on both.
- Describe known platform limitations instead of claiming parity without testing. Do not interrupt media transfers during an update.

## Studio account access (30 November 2026)

The user's current request supersedes the earlier invite-only privacy mandate for this studio deployment.
For the LAN pilot, users register with email and password and wait for manual administrator approval.
The claimed email is marked unverified; registration never grants administrator privileges.
Every approved studio account automatically receives editor access to existing and future studio projects;
users do not request access project by project. Individual identities, authenticated metadata/media routes,
and administrator approval remain mandatory. Disabling an account ends its access.

Keep the underlying per-project membership mode available for other deployments and existing isolation tests.
The host explicitly enables studio-wide access. Project ownership still controls source folders and project
settings; studio-wide review access does not grant host administration. The LAN
client app always opens SAM HOST Prime at https://10.1.0.113:8443, with no host to choose, and accepts
only Prime's pinned certificate there (PinnedHost in AppShared/StudioWebView.swift), so a Mac needs no
trust setup. A new certificate on Prime needs a new client build. Browsers still need normal trust.

## Source of truth and playback order (4 December 2026)

SAM HOST Prime is the absolute source of truth. It owns the authoritative catalogs, projects and accounts,
and serves them to any registered S.A.M. user. It replaces SAM HOST M1, which is to be retired once Prime
has been verified.

A registered user on 10.1.0.0/23 plays media from the first of these that is available:

1. SAM_CACHE proxies read from the Avid NEXIS volumes mounted on that workstation (SAM and SAM_CACHE).
   Camera originals are used only when asked for.
2. Local copies the user has made on that workstation.
3. Streaming from SAM HOST Prime.

Playback from the workstation's own mounts is a requirement that is not yet implemented.

Clients maintain account-specific, bounded local
metadata and compact review caches; they never copy the live host SQLite database. Video starts at once: an already
prepared compact-v1 review, otherwise the verified proxy while the review is prepared behind it. Editorial proxy downloads preserve their identity and quality; where the host has to convert a proxy that
is not already HEVC for delivery, the converted copy uses the low-rate remote preset.
S.A.M. is a media asset manager, not an editor: proxies the host generates for viewing are 720p at about
0.6 Mb/s (compact reviews in H.264, managed remote proxies in HEVC) to save streaming and disk space.
SAM HOST Prime makes compact reviews for the whole library in the background.
Manual registration requires administrator approval and no email code. Email-based recovery requires a tested
sender; administrator-assisted owner recovery uses a five-minute, single-use reset code, followed by the
user entering their new password locally. Never introduce a shared default login or reusable bypass code.
