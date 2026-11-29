# S.A.M. desktop/browser parity mandate

The user requires browser S.A.M. changes to appear in desktop S.A.M. and vice versa.

- S.A.M. is the user-facing desktop name. Retain the existing bundle identifier and catalogue locations so upgrades preserve data.
- The main desktop workspace embeds the same locally served web application, routes and APIs used by browser S.A.M. Do not duplicate project, clip, search, review or sequence workflows in a separate native implementation.
- Implement workspace features in the shared web application and server so both surfaces receive the same behavior. Use native views for host administration, OS integration and diagnostics.
- Both surfaces use one running host and authoritative catalogue. Do not create a separate desktop database or copy a live SQLite database.
- Verify workspace changes in a browser and the embedded desktop WebKit view. Keep authentication, downloads, folder picking, playback and source recall working on both.
- Describe known platform limitations instead of claiming parity without testing. Do not interrupt media transfers during an update.

## User and project privacy mandate (23 November 2026)

The user requires individual sign-in and a private workspace for each person. Users see their own
projects and only other projects they were explicitly invited to. Earlier briefs saying every
editor sees the full catalogue are superseded. Enforce membership on server APIs and media access,
not just by hiding sidebar items. Do not present the current local Studio owner session and
project invite links as a completed multi-user account system. The host manages all identities, sessions and private project memberships. Independent desktop
clients sign into that host; they do not create a second host catalogue. Registration requires a
name and verified email code (one factor), with phone numbers reserved for later. Host installer
downloads require a verified account. Live email registration must not be enabled until an approved
email sender is configured; never add a production bypass code or shared default account.
