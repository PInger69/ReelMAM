# S.A.M. projects, storage and remote access

## Studio storage and compute plan

Use storage that can sustain concurrent review and proxy generation. Keep the live catalog on the active host’s local SSD and verify its backups before moving a host. Avid NEXIS and other mounted volumes can hold source and managed proxy files.

The default ComfyUI worker address is http://127.0.0.1:8188. To move visual inference, install the same Strada nodes and pinned model on the new worker. Bind ComfyUI to its private interface and restrict access to the S.A.M. host. In **Settings → Remote Sharing → S.A.M. visual search**, enter the worker’s private HTTP or HTTPS address and choose **Test & Apply**. S.A.M. sends a generated image and test phrase and verifies model compatibility before saving the address. Jobs already submitted finish on their original worker. The studio keeps its index and serves the same editor address.

## Create a customer project

Expand **Projects** in the sidebar and choose **New Project**. In S.A.M. Studio Host, you can also use **File → New → Project**. Enter the job name and optional customer. To reopen a project, choose its name in the sidebar. Each project starts private to the owner who created it.

Use **Add Source Folder** to choose any readable folder mounted on the host. Local disks, USB storage, NEXIS workspaces and SMB shares are supported by the same workflow. **Enter host folder path** accepts an absolute Mac path. The folder chooser runs on the studio Mac. Adding a folder records its location. Only **Scan**, beside a saved folder, starts a recursive catalog pass. The scanner first counts supported media filenames below the selected root, including nested camera and package folders, then reads each file’s metadata. It skips symbolic links, AppleDouble sidecars and macOS housekeeping directories. The Project shows the discovery count and timing separately from files catalogued, skipped entries, time to the first catalogued clip, and elapsed time. **Open project clips** displays catalogued files as they arrive, before proxy generation. The studio owner can open the list without choosing initials. A scan probes files and can reuse matching verified proxies registered in the studio catalog. Proxy encoding and AI analysis have separate lifecycles.

The folders inside each source folder appear in the project sidebar under **Folders**, as bins nested the way they are on disk. Each folder bin shows the clips in that folder and in the folders below it. A scan keeps them current: new folders with media appear, a folder whose clips have all gone disappears, and a moved clip moves to its new folder's bin. Folders without supported media, and generated **Proxies** and **Thumbnails** folders, have no bin. Folder bins are separate from the bins people make under **Bins**, which a scan never changes. Removing a source folder removes its folder bins. Projects scanned before this existed get their folder bins when the host next starts.

Multiple projects may reference the same folder. Each project owns its catalog and editorial metadata. S.A.M. reuses technical source metadata for unchanged files. Adding overlapping folders or rescanning the same path keeps a single clip in each project.

To rename a project as its owner, open it, select **Project Settings** from the gear, edit **Project name**, and choose **Rename project**. Existing links use the project ID and continue to open the same project.

### Browse the bin and open the player

Choose **All Clips** for the entire project or a saved bin name for its members. Both views include clips awaiting proxies. Click a row to inspect it. Double-click the row or press **Enter** on it to expand the player. **Back to** the bin, **Esc**, and the browser Back button restore the same list, filters and scroll position. Selecting the bin in the sidebar clears the search and date filters. Use **Next** for bins larger than 500 clips.

Scan saves a representative JPEG in the project catalog when a source decoder, system thumbnail provider or verified proxy supplies a frame. The thumbnail survives a disconnected source and travels in a project metadata backup. The studio browser plays a verified proxy first. Before one is available it can stream a compatible mounted original at source resolution, including seeking and sound. For Sony X-OCN the player can also use a matching H.264 daily from the project.

To give invited LAN or internet members the same original playback, the project owner can turn on **People with access → Allow members to play original files before proxies are ready**. This is off by default. Enabling it gives invited browsers the original file bytes, which recipients can save.

### Sony MXF camera cards

**New footage.** Every hour, and when you press **Check Now** in Project Settings, the host compares each project's folder on shared storage with its catalog. Media that is not yet catalogued and has been unchanged for 15 minutes is scanned, its folder is added as a source if it is new, and its proxies are queued on the next pass. Project Settings lists the files first seen today and yesterday. The watch covers the folder that contains all of a project's source folders, never a whole volume, and writes nothing to the source volume.

Start a source scan in **Project Settings → Source folders → Scan**. You can close the browser while the host works. If the host quits or restarts, reopen S.A.M. It automatically resumes the active source and shows its progress in Project Settings. If the drive is offline, remount it at the same path. S.A.M. retries every 15 seconds. It saves each catalogued file and each completed thumbnail attempt on the host SSD. An interruption during folder discovery repeats the directory listing. Folders you have only added wait for you to click **Scan**.

**Playing mixed camera formats.** Select a video in **Clips**, or double-click to open the full player. S.A.M. tries a verified proxy, a matched daily, or the original according to your project access. For Avid DNxHD and DNxHR, or when the browser rejects a ProRes or other video, the host can prepare an H.264 MP4 from that same media. The player shows **Browser preview** when ready. The first viewing waits for encoding. Later viewers reuse the host copy. This review copy fits within 1280 × 720 and uses the first audio track mixed to stereo. The host keeps a replaceable playback cache alongside the project registry. Editorial downloads and finishing use the project's registered proxy and original asset ID.

For Sony X-OCN, open the MXF in the bin. A matched daily or verified proxy can play immediately. When neither is available, a project owner can select **Prepare playback with Resolve** in the inspector. Leave the source and managed storage mounted while the studio worker renders and verifies the proxy. If a format needs a decoder that the host lacks, ingest a compatible proxy for that original.

Add the parent card or archive folder and click **Scan**. Keep each original MXF beside its camera XML, for example `C0001.mxf` and `C0001M01.xml`. For Sony X-OCN, S.A.M. reads the recorded raster, codec variant and pixel aspect from that XML. The MXF supplies the timeline timecode, frame count and audio channels when its container can be probed. Rescanning updates existing entries in place.

Double-click the MXF row. When one H.264 MOV or MP4 in the project matches one X-OCN original by clip name (ignoring extension), known nonzero start timecode, drop-frame setting, frame rate and frame count, the player shows **Daily preview** and the daily’s filename. The MXF borrows its cached thumbnail. Playback needs the daily online and uses the project’s original-sharing permission. Ambiguous matches are skipped. **No proxy** means the MXF still needs a registered editorial proxy for download or conform. Dailies can have different audio and framing.

Open **Media Status** for counts across your projects. **Needs proxy** counts unique online video originals without an available editorial proxy. An offline original gets a red thumbnail outline in the clip grid and list. Its registered proxy can still play. Project owners can see the last known source path in the clip inspector.

In the studio browser, open **Project settings → Sony X-OCN previews → Generate missing previews**. This queues scanned X-OCN originals with a catalog fingerprint and no online matching daily or accessible managed proxy. To test one file or generate an editorial proxy for a clip that already has a daily, open its MXF row and choose **Generate preview for this clip**. Project settings shows progress and any failure. Clips render smallest picture first. **Cancel Queued** removes the clips that are still waiting; the clip rendering now finishes. **Clips that need attention** lists each failed clip with its own reason. Camera RAW (Sony X-OCN, Blackmagic RAW) is decoded by Resolve under colour management and rendered to Rec.709; a camera RAW proxy made without colour management is treated as out of date and made again. A failed clip stays available for retry. Three consecutive failures pause the rest of that project. Queued jobs resume when the host reopens. Starting a scan and requesting a preview are separate actions.

The studio Mac needs Resolve and the FFmpeg tools. Leave Resolve closed or in an empty Untitled Project. S.A.M. renders one original at a time, and where the original lives decides how it is read, whatever its format. An original on the NEXIS SAM or XR workspace whose proxy goes to SAM_CACHE or XR is read in place: Resolve opens it from the mount, nothing is copied to the host SSD, and S.A.M. confirms before and after the render that the original and both mounts are unchanged. An original anywhere else is staged through a read-only file descriptor, its temporary SSD copy is verified with SHA-256, and Resolve is given that local copy. It can start Resolve headless, render the camera picture once to HEVC and copy the source audio tracks into a QuickTime file. It checks source identity, timecode, frame rate, frame count, display aspect and audio track layout, then registers the asset ID and source revision. The browser can stream or download the same verified file. For finishing in the studio Resolve panel, choose this project's metadata catalog and use **Reconnect Originals** with the source mounted. Choose an existing dedicated folder under **Project settings → Studio storage → Change project proxy folder**. Keep it outside the camera archive. The live project catalog stays on the host SSD. A project-specific proxy folder receives a checked catalog and source-map snapshot under **Catalog Backups** every 25 completed clips and at the end of a batch. These snapshots include the catalog, clip IDs, media paths, thumbnails and project folder list. Studio sign-in credentials are stored separately. Each managed proxy also has a link record beside it on the proxy storage (`<proxy>.sam-link.json`) naming its original, the original's fingerprint and revision, and the clip ID. It is written when the proxy is published, so the proxy storage is always a complete record of which original each proxy belongs to, while the live catalog stays on the host SSD. **Record and Rebuild Proxy Links** in Project Settings writes any missing records and registers any proxy whose record and embedded identity both match a catalogued original; it never removes anything. An offline managed volume must be remounted before retrying.

## Give someone access

Use **People with access** inside the project. Enter a name, choose **Viewer** or **Editor**, and select **Create invite**. Copy the private link to that person. Studio Remote Sharing must be running at the configured public HTTPS address for remote access. **Revoke** blocks the invitation on the next request. The host owner manages sources, scanning and membership. Viewers can search and stream available project proxies. Editors also have the proxy download and manifest controls and can save supported cast bins. Any client playing a video receives its media bytes.

Each request opens the catalog authorized by the grant. Legacy Remote Sharing invites continue to address the original studio library. New project-only media lives in a separate catalog. Opening a project does not import it into the legacy library. Each person receives a separate invitation for each project they join. Membership cannot revoke access a user already has through another project or directly on a storage share.

## Keep an offline original searchable

| Storage | Contents and behavior |
| --- | --- |
| Media type | S.A.M. automatically labels items **Video**, **Audio** or **Image**. Use **Media type** above the clip list to filter, or type a media type in **Search footage**. A movie with sound is Video. An audio recording with cover art is Audio. Existing records use catalogue metadata offline. Scan a source folder to discover audio files skipped by older builds. |
| Source folders | Original media remains where the operator put it. The clip inspector checks whether the host can read its saved path. A disconnected drive or missing file shows **Source offline**. Remounting at the same path restores that availability indicator when the clip is reopened. In Project Settings, **Remove** detaches a folder and clears its exclusive clips from that project, including search results, bins, reviews and timeline cuts. Clips under another configured source in the project stay available. The action changes catalogue references only. Finishing requires the correct original. |
| Managed proxy folder | One studio proxy root serves all projects. Find the current path in **Project settings → Studio storage**. Set the folder for new proxies in **S.A.M. Studio Host → Settings → Dialogue & Storage → Proxy storage**. A verified proxy on available storage can play with the original offline. A registered but unavailable proxy is flagged in clip details. Changing the destination requires planning migration for previously registered proxies. |
| Project metadata | The host keeps project catalogs and the source metadata cache under its local Application Support directory. Search reads the project catalog. An unavailable source, partial scan or empty rescan preserves previously catalogued clips. Project clips can expose the verified proxy registered at scan time. A new scan alone never makes a proxy or a face/visual index. |
| Backup destination | **Back Up Project Metadata** saves a uniquely named snapshot bundle to a folder selected by the owner. The bundle contains a checked SQLite catalog and a JSON description of the project and its source folders. The snapshot contains proxy references. Protect proxy media separately. A full host recovery also requires the studio registry, grant and audit records and appropriate key material. The project snapshot can be opened for recovery inspection. Automatic full-host restore and failover are separate deployment work. |

For production, use an always-on managed proxy volume with disk redundancy, an independent versioned backup of the proxy files and local host metadata, and a periodic recovery test. Keep the live SQLite WAL catalog on local persistent storage. Write completed snapshots to separate backup storage. Confirm the actual storage, backup schedule and recovery behavior before claiming redundancy. [SQLite WAL limitations](https://sqlite.org/wal.html) · [SQLite Online Backup API](https://sqlite.org/backup.html)

## Studio transport and clip routes

New target `Sources/StradaMAMRemote` (macOS, Network.framework), tests in
`Tests/StradaMAMRemoteTests` (20 tests, including real sockets and TLS).

| Piece | File | What it does |
| --- | --- | --- |
| HTTP/1.1 parsing | `HTTP.swift` | Strict request parser (no bodies, 16 KB header cap), response model, `Range` parsing |
| Editors and tokens | `EditorGrants.swift` | `GrantStore` (own SQLite file), `invite`, `authenticate`, `revoke`; `InviteLink`; failed-sign-in throttle |
| The API | `RemoteAPI.swift` | Router: catalogue and proxy routes below. Pure request-in / response-out |
| The server | `RemoteServer.swift` | `NWListener`; loopback-only plain HTTP (behind a tunnel) or TLS with an identity; streams files in 512 KB chunks with back-pressure; keep-alive, idle timeout, connection cap; `PinnedCertificateDelegate` for the client side |

Routes (all `GET`/`HEAD`; every `/v1` route needs `Authorization: Bearer <token>`):

| Route | Returns |
| --- | --- |
| `/healthz` | `ok`, unauthenticated, for the tunnel's health check; says nothing about the library |
| `/v1/me` | the signed-in editor: name and locked initials (or none yet) |
| `POST /v1/me/initials?value=MR` | the one write an editor makes: lock in 2–4 letters or digits at first sign-on. Same value again is fine; a different one is refused (409) until the owner resets it |
| `/v1/info` | server name, API version, clip count, the signed-in editor's name |
| `/v1/assets?q=&bin=&day=&utcOffset=&hasProxy=1&limit=&offset=` | page of clips: name, reel, picture format, frame rate, duration, start timecode, audio channels, notes, original size, and the best ready proxy (id, bytes, etag, Mbps). `q` is the catalogue's full-text search (names, notes, dialogue, tags, markers, people); `day` is the shoot day |
| `/v1/assets/{id}` | the clip plus markers and subclips, dialogue, tags, and the bins it is in |
| `/v1/assets/{id}/poster` | the catalogued JPEG for the current source revision, available to the clip’s project members |
| `/v1/assets/{id}/original` | byte-range playback of a compatible online source before a verified proxy is available. The studio owner can preview it locally. Invited members require original sharing in that project and locked initials. |
| `/v1/search?q=` | search hits with time offsets and snippets |
| `/v1/bins` | bin tree with clip counts (smart bins included) |
| `/v1/manifest?bin=&day=&q=` | every proxy a bin / day / search would download, with sizes and the total, for the background downloader |
| `/v1/proxies/{proxyID}` | the **verified editorial proxy** (428 until initials are locked, 202 while the file is being checked or prepared, 503 if preparation failed) with: `Range`, `If-Range`, `ETag` / `If-None-Match`, `HEAD`. The only route that returns media |

The clip delivery routes are read-only. Owner project administration and permitted editorial actions are authenticated separately. Member responses omit: source paths, bookmarks, fingerprints, volume layout beyond the volume name, face
embeddings (biometric), anything writable. There is no route that accepts a file path.

## Threat model

What is worth stealing: **unreleased feature footage** (even at proxy quality), plus the dialogue
transcripts (script content). What is worth breaking: the mini, which holds the only copy of the
ingest state.

| Threat | Control |
| --- | --- |
| Internet scanner finds the endpoint | Nothing answers without a valid token, except `/healthz` (a constant string). Tokens are 256 random bits, so guessing is not feasible. Failed attempts are throttled per caller (10 per 5 minutes, then 429); valid tokens are never throttled, so a stranger cannot lock editors out |
| Invite link leaks (chat, email) | Token is per editor and revocable at once; invites can carry an expiry. Link is a credential: send it over a private channel. Planned: single-use claim that swaps it for a device-bound credential |
| Editor leaves, or laptop is lost | Revoke that editor; the next request fails (tested, including mid-session). Other editors are unaffected |
| Database copy or backup of the mini leaks tokens | Only SHA-256 of each token is stored; the token is shown once at invite time. The editor's app keeps its copy in the Keychain |
| Path traversal / reading originals through the API | No path in any request. A proxy is addressed by catalogue ID; the file must be `ready`, verified against its source (`mismatch == nil`), a regular file whose symlink-resolved path is inside a configured proxy folder, and not the source path of any catalogued clip. All tested, including symlink escapes |
| Eavesdropping or tampering on the way | Behind a tunnel: the tunnel's public TLS. Direct or via a passthrough relay: the mini terminates TLS with its own certificate and the invite carries its SHA-256 fingerprint; the client trusts only that (tested) |
| A relay operator reading footage | Only if the relay terminates TLS (Cloudflare does). With a TCP passthrough relay and a pinned certificate it sees ciphertext and sizes only |
| Slow-client or connection-flood abuse | Idle timeout 60 s, 128-connection cap, header size cap, no request bodies, chunked streaming so memory stays flat |
| Editor shares the footage onward | Pilot media has no watermark. The tamper-evident audit trail records which editor pulled which proxy, when and how much. That shows who had access; it does not identify the leaker from a leaked file, and cannot stop someone filming a screen |
| Mini is compromised through the server | Small surface (about 1,000 lines, read-only, no parsing of untrusted bodies). Run the server in the app's process only while Remote sharing is switched on; planned: move it into a separate low-privilege helper |

A project grant authorizes one project catalog. Bins organize that project’s clips. Legacy studio-library grants retain their existing library scope.
Out of scope for now: end-to-end encryption of files at rest on the editors' laptops.

## Authentication and invites

1. Owner chooses **Invite editor**, types a name. `GrantStore.invite` makes a `sxr_…` token,
   stores only its hash.
2. The app builds `stradaxr://join?host=<public host>&token=<token>[&fp=<cert sha256>]` and the
   owner sends it. The app registers the `stradaxr` scheme; opening the link in Remote mode
   stores host and token in the Keychain.
3. Every request sends `Authorization: Bearer <token>`. For AVPlayer streaming, set it through
   `AVURLAssetHTTPHeaderFieldsKey` (works on current macOS); the fallback is a local
   `AVAssetResourceLoader` that adds the header.
4. **Revoke** sets `revokedAt`; checked on every request.

## Pilot delivery, initials and the audit trail

The studio shares registered, verified HEVC files with invited editors. The first request checks the file. The browser and Resolve panel wait for that check and use the same endpoint for seeking and downloading. A clean HEVC file is served byte for byte. Its asset ID and source revision are returned in the authenticated response.

New Strada remote HEVC proxies carry the asset ID and omit the studio source-path tag. For a legacy HEVC with private path metadata, the server makes a cached MOV by copying the compressed picture and sound packets and rebuilding the container metadata. Existing H.264 or ProRes-only libraries can still produce a cached HEVC compatibility copy. The studio pilot adds no watermark. Existing invites, initials and the audit log still apply.

### Initials

At first sign-on the app asks for 2–4 letters or digits and sends them once (`POST /v1/me/initials`).
The server locks them to that editor; they cannot be changed from the editor's side, only reset by
the owner. They name the editor in every audit entry, and proxy downloads are refused (`428`) until
they are set.

### Audit trail

Built to be tamper-evident and to fail closed (`AuditLog`, in its own database file).

| Property | How |
| --- | --- |
| Complete | Every authenticated request, including refused ones, is an entry: time (ms), editor id, name and initials, method, path, sorted query, status, bytes promised, `Range`, caller address. Failed sign-ins are entries too (no token / unknown token / revoked / expired), attributed to the editor when the token is known. Owner actions (invite, revoke, reset initials) are entries. Tokens are never written down |
| Actual bytes | A second `transfer` entry, linked to its request, records the bytes really sent and whether the download `complete`d or was `interrupted` |
| Written first | The entry is stored before any response is sent. If it cannot be stored, the request gets `503` and nothing is served (tested) |
| Append-only | Database triggers refuse any update or delete of an entry (tested) |
| Tamper-evident | Each entry holds an HMAC-SHA256 over its contents and the previous entry's hash, keyed with a secret kept in a separate file (mode 0600, `loadOrCreateKey`). `verify()` re-computes the chain and names the first bad entry. Editing an entry, removing one from the middle, or rebuilding the chain without the key all fail verification (tested, with the triggers deliberately removed) |
| Truncation | Cutting entries off the end leaves a valid shorter chain, so it is caught by an **anchor**: the latest sequence number and hash, noted somewhere the file cannot reach. `verify(against: anchor)` fails if the log is shorter or differs |
| Durable | Own SQLite file, write-ahead log with `synchronous = FULL`: an entry that was acknowledged survives a crash or power loss |
| Not floodable | After 10 failed sign-ins in 5 minutes from one address nothing more is logged for it, so a scanner cannot fill the disk |
| Exportable | `exportJSONLines()`: one JSON object per line, oldest first |

**Limits, stated plainly.** Someone with both the log file *and* the key can rewrite history, so keep
the key out of the file's backups and (when the owner screen exists) record an anchor regularly, for
example emailed to the owner once a day. Bytes in a `request` entry are what the response promised;
the `transfer` entry is what was sent. A server crash between the two leaves a request without a
transfer, which is itself the record that it never finished. Nothing here stops an editor
screen-recording footage they are allowed to see. Failed sign-ins past the throttle limit are not
logged individually.

There is no screen for the log yet (step 3).

## S.A.M. browser access and visual search

The studio operator can choose **Open S.A.M. in Browser** on this Mac with public sharing off. This creates a loopback session with separate, expiring local credentials. Remote editors use their personal HTTPS invite. Once a verified shared proxy is indexed, searching for a visual description returns clickable timecoded thumbnails as well as the existing text results. The visual results respect the selected bin and shoot day. ComfyUI runs at the private endpoint selected by the studio owner. The default uses loopback. [Set up the worker and run the visual-search test](../Integrations/ComfyUI/README.md).

## The browser app for editors (built)

Decision: editors use the **browser**, not an installed app. The mini serves the app itself
(`WebApp.swift`: one HTML page, CSS and about 250 lines of JavaScript, no outside libraries), so there
is nothing for an editor to install or update, and it works on any computer with Safari or Chrome.

- **Open an invite:** `https://<host>/join#<token>`. The token is after the `#`, which a browser never
  sends to the server, so it cannot reach a log. The page trades it (`POST /v1/session`) for an
  `HttpOnly`, `SameSite=Strict`, `Secure` cookie, removes it from the address bar, and from then on the
  cookie authenticates everything, including video playback and downloads, which cannot carry a header.
  Revoking the editor kills the cookie at once. Sign out clears it.
- **First sign-on:** the page asks for the editor's initials (2–4 letters) and locks them.
- **Browse:** bins (nested, smart bins marked), shoot-day picker, search across names, dialogue, tags,
  markers and people; a table of clips with reel, picture format, duration, start timecode, proxy size.
- **Play:** a clip opens with the verified HEVC file in the player, with source timecode following the
  playhead (drop-frame correct, checked against the Swift code's own test values), markers and dialogue
  that seek on click, the search match highlighted, Space / J / K / L and frame stepping (← →, Shift for
  ten). While the mini makes the editor's copy the first time, the page waits and polls.
- **Download:** one clip at a time through the browser's own download. Bulk pulling of a whole bin or
  day into a folder, in the background, with resume, is **not** something a browser can do reliably
  (Safari cannot choose a folder or run background downloads; only Chrome can write to a chosen
  folder), so that stays the small downloader still to build. If editors mostly view and review, the
  browser alone is enough.
- **Security:** a strict content security policy (own files only, no framing, no referrer, no outside
  loads), the page builds everything with `textContent` and never as HTML (a test fails if the script
  uses `innerHTML` or any outside address) because clip names, notes and dialogue are data, not markup;
  writes (initials, sign-in, sign-out) need an `X-StradaXR` header that another website cannot add, so a
  forged cross-site request is refused.
- **Certificate:** a browser needs a certificate it trusts. Directly on the owner's line the mini now
  gets one itself from Let's Encrypt and renews it (next section). Behind a tunnel the tunnel supplies
  it. The mini's self-signed certificate (pinned by the native design) makes browsers warn, so it is
  only for a native client.
- **Not yet:** poster thumbnails in the table, and viewing on a phone is untested
  (the layout adapts to narrow widths).

## Directly on the owner's line, with a trusted certificate (built, not yet tried on the real line)

The owner has a symmetric 1 Gbps business fibre line with a static address and no hosting
restrictions, so the first thing to try is the simplest: editors connect straight to the mini, and
nobody else carries the video. This is the *Directly to this Mac* setting with *Get a certificate
browsers trust* switched on.

What the owner sets up once:

1. A domain name for the mini (a new domain, or a subdomain of an existing one) with an **A record**
   pointing at the line's static address. Any DNS host works; nothing is needed from it but that record.
2. On the router, **port 443 → the mini's sharing port** (8443 by default) and **port 80 → the mini's
   port 80**.
3. In *Settings › Remote Sharing*: the address, the trusted-certificate switch, and their own tick on
   the Let's Encrypt Subscriber Agreement. Nothing is requested from Let's Encrypt without that tick.

How it works (`PublicCertificate.swift`):

- `ACMEClient` speaks the ACME protocol (RFC 8555) to Let's Encrypt with an account key kept on the
  mini. It proves control of the name with the **HTTP check**: Let's Encrypt fetches
  `http://<name>/.well-known/acme-challenge/<token>` from the internet, which is why port 80 has to
  arrive at the mini, at first issue and at every renewal.
- The plain port 80 is a separate, tiny listener (`ChallengeResponder`): it answers those checks and
  redirects everything else to the HTTPS address in the settings (never to a Host header a stranger
  sent). It does not serve the catalogue or a proxy, even with a valid token (tested).
- The certificate and its intermediate are stored in a passphrase-protected file (0600) and sent as a
  chain, since browsers do not all fetch a missing intermediate. The loose private key is deleted.
- **Renewal** is automatic: while sharing is on the hub checks every six hours and renews once two
  thirds of the certificate's life has gone (day 60 of 90 today; it follows shorter lifetimes as Let's
  Encrypt brings them in). The listener swaps to the new certificate without cutting off downloads in
  progress. If a renewal fails the old certificate keeps serving, the reason shows on the owner's
  screen, and it tries again later.
- **Rate limits:** Let's Encrypt allows only a few failed checks an hour per name, so after a failure
  the next attempt waits 12 minutes, and the error says what to fix (DNS record, router port 80).
- Issues and failures are written to the audit trail as owner events.
- Invites carry no certificate fingerprint in this mode (it changes at each renewal; the system's
  trust is used instead).

Tested against a stand-in authority that enforces the protocol (signed requests, nonces, a real HTTP
fetch of the check, a root → intermediate → server chain) and a client that trusts only that root
and checks the name like a browser. **Not tested:** the real Let's Encrypt service, the real router,
and real browsers on the real name. The first real request is the test; `ACMEClient.letsEncryptStaging`
exists for a dry run that does not count against the limits but there is no switch for it on the
owner's screen yet.

Still open for this route: the mini's public address is visible to anyone who looks up the name, so
the sign-in throttle and the connection cap are what face the internet (no third party absorbs a
flood); a DNS-based check (no port 80) and automatic DNS updates for a line without a static address
would need the DNS host's API and are not built.

## Getting through the network with no router changes

The mini makes only *outbound* connections; editors connect to a public address that the relay
forwards to the mini.

Candidate: **Cloudflare Tunnel** (`cloudflared` on the mini). It needs no inbound ports and gives
a public hostname and certificate.

**Terms risk, not resolved.** I could not confirm from Cloudflare's own text whether tunnelled
traffic is covered by the CDN restriction on serving a disproportionate amount of video or other
non-HTML content that is not hosted on a Cloudflare service (Stream, R2, Images). Cloudflare's 2023 post
([Goodbye, section 2.8](https://blog.cloudflare.com/updated-tos/)) moved that restriction into the
CDN service terms; whether Tunnel is "the CDN" for this purpose was not clear from what I found, and
a forum reading says video over Tunnel is still not allowed. At roughly 5 editors × 36 GB per day (maths
below) this is exactly the kind of use that could get the account throttled. **Action for the owner:**
ask Cloudflare in writing, or assume it is not allowed for bulk proxies.

Because of that the server does not care what carries it. The options, in the order to try them:

1. **Cloudflare Tunnel**, if Cloudflare confirms in writing, or for the catalogue / API only while
   bulk proxy download goes another way.
2. **Own relay on a rented server** (a small VPS with generous included traffic): the mini holds
   an outbound connection to it; it passes editors' TLS straight through to the mini (SNI
   passthrough, e.g. with `rathole` or `frp`, or a few hundred lines of our own). Costs a few euros
   a month, no third-party terms, the relay cannot read the traffic, and it is exactly what the
   direct-TLS mode and the certificate pin in the invite are for. This is my recommendation if
   option 1 is not clean.
3. **Peer-to-peer (QUIC with NAT hole punching) with relay fallback.** Best throughput and no relay
   bandwidth, but several editors will sit behind networks where hole punching fails, and it is the
   most code. Only worth it if relay bandwidth cost or latency turns out to matter.

Hosted mesh "funnel" products are the same question as option 1 (a third party carrying video)
and are not simpler than option 2, so they are not on the list.

## Bandwidth maths

Remote proxy target: **8–12 Mbps** video (planned HEVC preset; H.264 fallback), audio compressed.
Existing proxies use uncompressed PCM audio: a 2-channel track is 1.5 Mbps, but a 16-channel
location recording is 12 Mbps, which on its own breaks the budget. The remote preset keeps the
**channel count** (editing apps refuse to attach a proxy whose layout differs) but encodes it as
AAC at 64–96 kbps per channel.

| Quantity | Figure |
| --- | --- |
| 10 Mbps | 1.25 MB/s, 4.5 GB per hour of footage |
| A shoot day, assuming 8 hours of camera time | ~36 GB of proxies (~43 GB at 12 Mbps) |
| Whole library, 120 TB of originals at an assumed average 600 Mbps | ~440 hours, ~2 TB of proxies (about 1.7%); 200 TB is ~3.3 TB |
| Pulling one day at the editor's 25 / 50 / 100 Mbps real downlink | 3.2 h / 1.6 h / 48 min |
| Live scrubbing of one proxy | needs ≥ 10 Mbps sustained, so the editor's first look can stream but bulk work must be pulled |
| Mini uplink, 5 editors each pulling a day | 180 GB/day out; at saturation 1 Gbps carries 5 editors at ~200 Mbps each |

With a **symmetric 1 Gbps connection** delivering about 900 Mbps in practice, the host uplink can support this example: it carries 5 editors streaming (50 Mbps) with room to spare, a shoot day leaves it
in about 6 minutes, and the first backfill of the whole proxy library (2–3 TB) takes 5–6 hours. The
limit becomes each editor's own downlink. Still planned (step 4): a per-editor rate cap of roughly
100–200 Mbps so one bulk pull cannot starve other editors or ingest.

Consequence for transport: with this uplink the cheapest, simplest path is option 2 (own relay with
TLS passthrough). Storing proxies in S3 / CloudFront would only add cost (about $450 a month of
egress at the numbers above) and put unreleased footage in a cloud account; keep it as a fallback if
the studio line ever becomes the problem. The relay needs a 1 Gbps port and a large traffic allowance.
Confirmed by the owner: it is a business fibre link with no restriction on hosting.

Resilience: downloads are resumable (`Range`, validated with `If-Range`, so a proxy re-rendered
mid-download restarts instead of splicing two files). The downloader works through the manifest in
the background, a few files at a time, and survives sleep and network changes.

## Relink on the editor's side (Find Source)

Proxies are untouched by transport: they keep the source's base name, start timecode, duration,
frame rate, reel name and channel count, plus the embedded asset ID. An editor cutting in Premiere or
Resolve with downloaded proxies exports a timeline; **Find Source** on the mini (or any copy of the
catalogue) resolves it to the originals exactly as today. Editors do not hold the catalogue's paths,
so conform stays with the owner. A read-only `resolve` route (timeline in, original names / reels /
timecodes out, no paths) is a possible later addition if editors need to check their own conform.

## Build order

1. **Server slice (done).** Token auth, catalogue read routes, proxy range serving, loopback and TLS
   modes, pinning helper, 20 tests.
2. **Remote proxy preset (done; rate since lowered to 720p at about 0.6 Mbps with 0.8 Mbps video peak and AAC
   at 64 / 96 kbps, so the sizes below and in the bandwidth table describe the earlier setting).**
   As first built, `ProxyPreset.remoteHEVC`:
   height capped at 1080, 10 Mbps average (scaled down for smaller pictures, never below 3 Mbps), 12 Mbps
   peak on the FFmpeg paths, short GOP without B-frames, `hvc1` tag. Audio keeps every track's channel
   count but mono and stereo tracks are AAC (96 / 160 kbps); a single track wider than 2 channels
   stays PCM on the native path, and the FFmpeg path uses AAC up to 8 channels in total. Same
   `-timecode`, reel and embedded asset ID as every proxy, and the existing `ProxyVerifier` checks it
   against the source. Works in the native (AVFoundation) pipeline and all three FFmpeg ones; the
   server ranks it first. Tested on synthetic clips through native and FFmpeg-software; **not yet
   measured on real camera footage**, so actual bitrate, quality and render speed are unknown, and
   the native HEVC encoder's bitrate is a target, not a guarantee (check it on a real day's footage
   before relying on the 36 GB/day figure). Not yet tried in Premiere or Resolve.
2b. **Watermark, initials lock and audit trail (done, server side).** As described above: 33 server
   tests plus FFmpeg tests that render a marked copy, check it against the source, confirm no server
   path is inside it, and confirm the mark is in the picture and in the lower-left quarter.
3. **Owner side in the app (built, not yet seen running).** *Settings › Remote Sharing* (`App/RemoteSharing.swift`, `App/Views/RemoteSharingView.swift`, over `RemoteHub`): on/off switch, how editors reach this Mac (relay passthrough / tunnel / direct), public address and port, proxy folder in use, editors list (status, initials, last seen, bytes pulled) with Invite, Reset Initials and Revoke, and the audit trail (entry count, Verify, Export, Copy Anchor, recent activity). The self-signed certificate is made by `ServerIdentity`. The relay or tunnel agent itself is not started by the app yet: the screen shows the local port to point it at. Compiles in Xcode; planned from here: Settings › Remote Sharing: switch on, pick proxy folder(s) and the
   editorial cache folder, choose transport; Invite editor / list / Revoke / Reset initials; audit log view
   with filters, Verify, Export, and a daily emailed anchor; the audit key in the Keychain (or a 0600 file); show the link and a QR. Start the server and the relay
   or tunnel agent as one switch. Needs the `stradaxr` URL scheme in `Info.plist`; if the app is
   ever sandboxed it also needs the network server entitlement (it is not sandboxed today).
3b. **Continuous ingest (done).** Watch folders (*Settings › Watch Folders*) import new clips by themselves and make both the local proxy and the `remoteHEVC` proxy, so editors always have something to pull; remote proxies are written under `<proxy folder>/Remote/` so they never replace the local ones. See `Sources/StradaMAMMedia/IngestEngine.swift`.
4. **Operations.** Warm the editorial cache overnight and evict old compatibility copies, per-editor rate cap and concurrent
   stream cap, last-seen in the editors list, generate and persist the self-signed certificate,
   token rotation, expiry defaults.
5. **Editor mode (browser version done, see above).** Still to build: the background downloader; the original plan was a Remote mode in the same app: a `RemoteClient` (the wire types are already
   `Codable` and shared), a read-only library view that reuses the grid, search, bins and dialogue
   panes against `/v1`, streaming playback through AVPlayer with the auth header, and the background
   downloader (first-run initials prompt; polls on 202): pick a bin or day, work through the manifest, resume on failure, put files in the
   editor's proxy folder under the names and structure the NLEs expect.
6. **Transport.** Decide the Cloudflare question or stand up the own relay (option 2), put the
   health check on `/healthz`, document the owner's setup, and measure from a real remote
   connection.
7. **Hardening.** Single-use invite claim with a device-bound credential, helper process for the
   server, per-editor / forensic watermarking only if the production's insurer or distributor requires tracing from the file.

## Open questions for the owner

1. Confirm the host uplink speed and service terms before enabling internet access.
2. ~~Watermark and audit trail~~: decided. StradaXR mark, lower-left quarter, same for everyone; initials locked at first sign-on; robust audit trail. Still to ask the insurer or distributor: is that enough, or is per-editor tracing from the file itself required?
3. Which transport: ask Cloudflare, or go straight to a small relay server we control?
4. How many editors at once, and do they stream to review or only pull and cut locally?
5. Grant each editor access to the projects they need.


### Virtual cast bins in the browser

Choose **Cast bins** and add everyone who must appear in the clip, or type **Find me all clips with both Alex and Jordan** in Search footage and press Enter. A clip can contain the people at different times. Each asset appears once. **Thumbnails** shows cached clip frames and **Metadata** shows clip name, reel, format, duration, match timecode and dialogue. Use Previous and Next to move through all pages. **Save bin** in the studio browser saves the people as a shared, dynamic bin. Editors can open it and refine their own view. No media is copied.

Enter **explosion** under **Spoken word or phrase** to search transcript lines in the current bin. **Any speaker** includes unlabelled lines. Selecting a named speaker requires an assigned label on the same line. The result cues the start of the matching transcript segment. The studio can set a label under **Dialogue → Label speaker**. Use the Mac app’s **Dialogue → Analyse with A.I.** to transcribe clips that have no text yet. Filename, reel and notes can further narrow the bin.

The background worker scans new verified proxies about every two seconds of footage and resumes from its saved position. The cast-bin header reports completed scans and the clip inspector reports scan progress. Short appearances between samples can be missed. A contribution to the cast index is per person and original asset. The same asset stays in a bin once regardless of its duration or number of saved samples.

Keep the live SQLite catalog on the host SSD. USB, mounted SMB and available AFP shares can supply media through the normal macOS mount paths. Membership and dialogue queries use the local database. Displaying a thumbnail checks its registered proxy and playback needs an online verified proxy. Before migrating to a faster host, make a consistent database backup, restore it on local SSD, reconnect mounts, verify proxy paths, permissions, editor access and timecode playback, and compare cast and transcript counts. Stop the old writer at cutover. Indexing throughput over the studio network still needs a measured ingest trial.

### Match playback and cast in S.A.M.

Visual hits and timecoded catalog hits start a two-second preview at the result, clipped to the available footage. Replay repeats the excerpt. Open full clip switches to normal playback. Each cast member appears once per clip. A named cast result and its inspector timecode open the first detected appearance. Object and action tags retain their recorded time ranges. Expand a repeated tag and select the timecode for the occurrence you want. The preview stops at two seconds or the end of the range, whichever comes first.

On the Mini, open **Find faces** in the studio browser. Unknown faces appear as thumbnails with a name field. Type a name and press **Enter**. The host automatically scans new verified proxies with Apple Vision and adds timestamps for returning cast. New unknown portraits appear as the scan progresses. The number beneath each portrait counts distinct clips. To correct a name, open **Named**. When a correction matches one other saved name, choose **Same person** to combine their records or **Different person** to keep two people with the same name. Studio naming uses the local authenticated listener. Remote editor invites retain read access to named sightings.
