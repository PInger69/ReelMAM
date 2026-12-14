# StradaXR A.I. MAM

For the current approved-user studio rollout, password sign-in, compact review copies and client cache, see [Studio client rollout](docs/studio-client-rollout.md). This supersedes older invite-only descriptions for this deployment.

A visually rich media asset manager for macOS. Catalogue every clip, generate proxies that
always lead back to the camera original, mark and scrub fast, and search footage by what is
said and shown in it.

## What works today

| Area | Status |
| --- | --- |
| Catalog (SQLite): assets, proxies, markers / subclips, transcripts, tags, faces, people | Built, tested |
| Full-text search across file names, notes, transcripts, tags, markers and named people | Built, tested |
| SMPTE timecode at any frame rate, with drop-frame for 29.97 / 59.94 / 119.88 | Built, tested |
| Picture formats: no limit on size or frame rate. Tested with UHD and DCI 4K at 23.976p / 24p, 8K, 8.6K, and the ATSC rasters including 1080i and anamorphic 480i | Built, tested |
| Format identification: ProRes profiles, ProRes RAW, DNxHR, XAVC, and camera RAW (Blackmagic RAW, Sony X-OCN / RAW, ARRIRAW, REDCODE, Canon, Nikon) | Built; RAW identification tested only with stand-in files, not real camera media |
| Ingest of MOV / MP4 / ProRes / MXF / MKV and other FFmpeg-readable formats | Built, tested |
| Proxy generation (ProRes Proxy and H.264) carrying source timecode, reel name, audio layout | Built, tested |
| Native Apple pipeline (AVFoundation + VideoToolbox) for ingest, proxies and thumbnails, with no external tools needed | Built; exercised by the macOS CI tests, speed not yet measured on real footage |
| Several renders at once, automatic fallback between pipelines, every proxy verified against its source, achieved speed recorded per proxy | Built, tested |
| FFmpeg as an optional extra for formats Apple's frameworks cannot open | Built, tested |
| Source recall: from a proxy file, or from a Premiere XML / Resolve FCPXML / EDL, back to the high-res source | Built, tested |
| Send to Editor: clip lists with timecode, reel, markers and subclips as FCPXML (Final Cut Pro, DaVinci Resolve) or XML (Premiere Pro), pointing at originals or at proxies only | Built; structure tested, not yet imported into the three apps |
| Finding originals that were moved or renamed, by content fingerprint; re-importing a moved original keeps its markers, proxies and A.I. data | Built, tested |
| Proxies made automatically on import; clips can be dragged from the library into an editing app | Built; not yet tried by hand |
| Bins: nested bins, smart bins saved from a search, drag clips in; sort and group by volume, folder, reel, day or format; a Locations list of drives and shares | Built; logic tested, interface verified only by the CI screenshot |
| Network storage: shares remounted under another name are re-found automatically; path mappings translate this Mac's paths to and from an editor's Windows or Linux computer | Built, tested with simulated volumes |
| More on-device A.I.: names of people, places and organisations in the speech, sound classification, animals, and how many people are in frame | Built; runs in the macOS tests on synthetic clips, not yet judged on real footage |
| External A.I. hooks: a service of your choice receives each clip's transcript and tags (never the media) and can return a summary and extra tags | Built; request and reply handling tested, not yet run against a live service |
| Subclip export: a marked range copied out of the original as its own file, without re-encoding, with its timecode moved on to match | Built; checked on the macOS build with ProRes, not yet tried by hand |
| StradaXR Ingest app: choose a card or volume and a storage folder in a window; clips already on storage only get a proxy, the rest are copied, checked and then proxied in the same pass | Built; the pass is tested end to end on Linux, the window is built and launched by the macOS CI, not yet run on a real card |
| Ingest client (`stradaxr-ingest`): headless copy, ingest and proxy rendering. Optionally offloads each clip off the card with a checksum-verified copy, then catalogues it and renders proxies into a library the app reads, as a single pass or continuously | Built; tested end to end on Linux and in the macOS tests, not yet run on a real card or ingest station |
| Caption building, SRT and WebVTT export; shot, label and face-cluster post-processing | Built, tested |
| Cuts editor: named sequences of cuts, played through from proxies; export as a timeline (FCPXML, Premiere XML, EDL) linked to the camera originals, or as a package with the originals copied and checked; a Rec.709 viewing look for log footage and `.cube` LUTs. See `docs/cuts-editor.md` | Model, exports, package, playback and look built and tested; the editor screen compiles but has not been run by hand; nothing imported into an editing app or tried on camera footage yet |
| Camera RAW decoding (Blackmagic RAW, Sony X-OCN / RAW, ARRIRAW, REDCODE ...) | Not built. These clips are catalogued, searchable and relinkable; playback and proxies need each maker's SDK |
| macOS app: library grid with hover scrub, player with JKL shuttle, frame stepping, mark in / out, markers and subclips, inspector | Written; verified only by the macOS CI build, not yet run by hand |
| On-device A.I. (Apple Vision and Speech): speech-to-text, shot detection, scene / object labels, on-screen text, face grouping | Picture and sound tests run on macOS. See project Face Detection below for real-footage coverage. |
| Project Face Detection (studio owner) | Open a project → Face Detection → Scan project proxies to scan existing proxies and keep scanning as new verified proxies arrive. Name a face once from the gallery. S.A.M. uses the confirmed portrait to link strong matches, and Review clips shows one entry per clip for that person. |

## Cinema logging, editable labels and scale

- **Dialogue** reads every live microphone channel (not just channels 1 and 2), cuts at quiet
  moments into short stretches, skips room tone, and is primed with set vocabulary plus the
  character names you give it (Settings › Dialogue & Storage). Slates ("scene 12A, take 3") become tags.
- **Picture labels** speak cinema: framing (single, two-shot, group), shot size (close-up to
  extreme wide), INT./EXT. Right-click any tag in the Coverage tab to rename or delete it; hide
  or reword a label across the whole catalogue in Settings › Picture Labels. Hand edits survive re-analysis.
- **Scale**: write-ahead-logged catalogue with indexes, resumable bulk import that skips clips already
  catalogued, lazy thumbnails, background offline checks, analysis and proxy runs queued a few at a
  time, adaptive frame sampling for long clips, and a proxy folder you can point at a large volume.
  Not yet measured against a real 200 TB library.

## How source recall works

Every proxy the app renders keeps the source's base file name, start timecode, duration,
frame rate, reel name and audio channel count — the properties Premiere Pro's *Attach Proxies*
and DaVinci Resolve's *Link Proxy Media* match on. It also embeds the catalog's asset ID in the
file's metadata. To get back to the original, it tries, strongest first:

1. the embedded asset ID (survives renaming and moving),
2. the catalogued proxy path,
3. the file name, narrowed by timecode and duration when camera names repeat,
4. the reel name.

Hand it a timeline exported from the NLE and it returns the same timeline pointing at the
sources, ready for online / conform.

## Working with an editor

1. **Send to Editor** writes the clips you are looking at — with markers and subclips — as a
   file the editing app imports. Choose *camera originals* when the editor has the sources
   (Final Cut Pro receives each clip with its proxy already attached), or *proxies only* when
   the editor works without them.
2. The editor cuts as usual. Every proxy matches its source's name, timecode, duration, frame
   rate and audio layout, and is checked against the source after rendering; a proxy that
   differs is flagged and never sent.
3. For a proxies-only edit, export the timeline from the editing app and open it with
   **Find Source**. Save the copy that points at the originals and import it to finish.

## The ingest app

**StradaXR Ingest** is a second app in the same Xcode project (scheme "StradaXR Ingest"), laid
out like a two-pane copy tool:

- **Sources** (left): every card reader, drive and iPhone connected to the Mac, listed as soon as
  it appears, plus folders added by hand (a share, a folder on a drive). Each shows how it is
  connected, read from the I/O Registry, e.g. "USB 3.2 Gen 2 · 10 Gbps". Anything below 10 Gbps
  is marked and a warning names it, since a slow cable or a hub is the usual cause of a slow
  offload. Tick the sources to copy from; several cards and phones copy at once.
- **Destination** (right): the folder on the NAS or a local drive to copy into. Each source gets a
  folder of its own name inside it (`cam 01`, `cam 02`…). Proxies on or off, the proxy format, and
  the library to add clips to.
- **Scan** lists every clip on the ticked sources with its size, date, where it will go, and
  whether it is **new**, **already at the destination** (the same content anywhere in the
  destination, under any name) or **copied before** (from the copy history this Mac keeps, or the
  library). New clips are ticked; tick or untick any of them, or filter the list by status.
- The bar at the bottom gives the clips and bytes ticked, the time the copy should take from each
  source's connection speed, and whether the destination has room.
- **Copy** processes one clip at a time per source. Mounted cards and drives use buffered copies
  with readback verification. The app catalogues completed copies, then starts the batch’s proxies.
  A failed clip stays selected for retry.
- With no destination chosen, mounted clips can be proxied where they already live.

### Copying a large clip from a cabled iPhone

Unlock the phone, trust the Mac, and keep it connected. Select a destination, select the clip
and click **Copy**. Ingest uses Image Capture to request up to 4 MiB at a time. It writes each
block before requesting the next and calculates SHA-256 over the bytes received from the phone.
**Checking** rereads the destination. The final movie name is published only after the file size
and both SHA-256 values match. The checksum is recorded in the Mac’s copy history when the
destination provides file identity metadata.

If the phone disconnects or a read goes unanswered for 90 seconds, the unfinished copy stays
beside the destination as `.ingest-partial`. Reconnect, scan and click **Copy** for the same
clip and destination. Ingest rereads the camera stream from byte zero and compares the saved
prefix before writing the remaining bytes. If the prefix differs, choose a fresh destination.
Older `.partial` files stay untouched. An existing movie at the target path can be compared
read-only. A size or checksum conflict leaves both versions in place.

## Installers and code signing

`scripts/package-mac.sh` builds both apps in Release and makes, for each, a disk image (drag to
Applications) and an installer package (installs into /Applications) in `dist/`. Every push builds
them unsigned in CI, as a check.

To make installers that open on any Mac with no warning they must be signed with a **Developer ID**
certificate (paid Apple Developer Program membership) and notarized by Apple:

- **On a Mac**, signed in to the developer account in Xcode (Settings › Accounts): create the
  "Developer ID Application" and "Developer ID Installer" certificates there (Manage Certificates ›
  +), save notarization credentials once with
  `xcrun notarytool store-credentials stradaxr --apple-id <apple id> --team-id <team id>`
  (it asks for an app-specific password made at appleid.apple.com), then run
  `scripts/package-mac.sh --sign "Developer ID Application: …" --installer-sign "Developer ID Installer: …" --notary-profile stradaxr`.
  `security find-identity -v` lists the exact certificate names.
- **On GitHub**, the **Release** workflow (Actions › Release › Run workflow, or a `v0.2.0` tag) does
  the same and publishes the installers as a release, from certificates and an App Store Connect API
  key stored as repository secrets. The workflow publishes stable releases only when both
  Developer ID signatures and Apple notarization are configured. Unsigned builds remain
  available as workflow test artifacts.

In S.A.M. Studio Host and StradaXR Ingest, choose **Check for Updates…** in the app menu. The
app downloads the official installer after you approve the download, verifies the published
SHA-256 and checks the StradaXR Developer ID and notarization before saving it in Downloads.
Finish active jobs and quit the app before opening the installer. In S.A.M. Client, use
**Download Host Update…** from a signed-in HTTPS workspace to download the package the host
administrator has published.

## The ingest client

`stradaxr-ingest` is the ingest engine without a window: a command-line program for a camera
card reader, a DIT cart or an always-on ingest Mac. It watches folders, takes each clip once it
has finished copying, catalogues it, renders the proxies, checks every proxy against its source,
and resumes where it stopped after a restart.

```bash
stradaxr-ingest /Volumes/CARD_A /Volumes/CARD_B
```

With no `--library` it writes into the MAM app's own library on the same Mac. To run it on a
separate machine, point both at one folder on shared storage:

```bash
stradaxr-ingest --library /Volumes/SAN/StradaXR --preset prores-half --preset remote-hevc /Volumes/CARD_A
```

Add `--copy-to` to offload first. Each clip is copied off the card, the copy is read back and
its checksum compared with the card, files that belong with it (`.sidecar`, `.RMD`, `.xmp`,
`.cdl`) go too, and the catalogue points at the copy, so the card can be wiped afterwards. Each
card keeps its own folder and layout under the destination, with a `checksums` list of every
verified file. Only clips and their sidecars are copied, not the rest of the card.

```bash
stradaxr-ingest --copy-to "/Volumes/RAID/Day 1" /Volumes/CARD_A /Volumes/CARD_B
```

`--once` ingests what is there now and exits, for scripts. `stradaxr-ingest --help` lists every
option. Build it with `swift build -c release --product stradaxr-ingest`, or in Xcode choose
the `stradaxr-ingest` scheme, which appears beside the app's because both are built from the
same package. Each build on GitHub also packages it with the app.

The app does not yet take a library folder of its own choosing, and does not refresh by itself
when the client adds clips while it is open.

## Player keys

| Key | Action |
| --- | --- |
| Space | Play / pause |
| J / K / L | Shuttle reverse / stop / shuttle forward (press again to double speed) |
| ← / → | Step one frame (hold Shift for ten) |
| I / O | Mark in / mark out (Shift goes to the mark) |
| X | Clear marks |
| M | Add marker |

## Layout

- `Sources/StradaMAMCore` — platform-independent model, catalog, timecode, proxy planning,
  relink and analysis post-processing.
- `Sources/StradaMAMMedia` — ingest, proxy rendering, thumbnails and source recall via FFmpeg.
- `Sources/StradaMAMAI` — macOS-only Vision and Speech analysis.
- `App` — the SwiftUI macOS app.
- `Tests` — unit tests plus end-to-end tests that run real FFmpeg.

## Running a build without Xcode

Every build on GitHub packages the app. On the repository's **Actions** tab, open the latest
successful run and download the **StradaXR-AI-MAM** artifact. Unzip it twice to get
`S.A.M.app`, move it to Applications, then clear the download quarantine once, because the
build is not signed with an Apple Developer ID:

```bash
xattr -dr com.apple.quarantine "/Applications/S.A.M.app"
```

## Building

Requires an Apple Silicon Mac with macOS 14+ and Xcode 16+.

The Xcode project is in the repository, so there is nothing to generate: open
`StradaXR A.I. MAM.xcodeproj` and press Run. Two schemes are offered: **StradaXR A.I. MAM** (the app) and
**stradaxr-ingest** (the ingest client).

To start from nothing in Xcode: on its welcome window choose **Clone Git Repository…**, paste
`https://github.com/PInger69/ReelMAM.git`, sign in to GitHub when asked, then open
`StradaXR A.I. MAM.xcodeproj` in the folder it clones.

The project file is generated from `project.yml`, and the build on GitHub regenerates and
commits it on `main` whenever it changes. After editing `project.yml` yourself, or adding a
source file to the app, regenerate it locally with XcodeGen:

```bash
brew install xcodegen
```

```bash
xcodegen generate
```

FFmpeg is optional. Install it (`brew install ffmpeg`) only if you need formats Apple's
frameworks cannot open, such as MXF or MKV, and to run the full test suite.

Run the tests (the media tests skip themselves when FFmpeg is not installed):

```bash
swift test
```

The catalog lives in `~/Library/Application Support/StradaXR MAM`; proxies and thumbnails in
`~/Movies/StradaXR MAM`.
A library created before the spelling was corrected, in folders named `StadaXR MAM`, keeps
being used where it is.

## Known gaps

- Camera RAW decode, playback and proxies need a bridge to each maker's SDK (Blackmagic RAW,
  Sony RAW / X-OCN, ARRIRAW, REDCODE). Until then RAW clips are catalogued by name, size and
  format only; their raster and timecode are filled in where the container exposes them.
- Interlaced sources are deinterlaced in their proxies.
- Formats AVFoundation cannot play (MXF, MKV, ...) play through their proxy.
- Apple Vision detects faces and groups nearby samples. The private ComfyUI SFace worker compares
  portraits against confirmed examples in that project. Uncertain matches stay available for
  review. Inspect individual frames from Review clips when a correction is needed.
- Speech-to-text uses Apple's recogniser; long clips may want a Whisper-based engine.
- Proxy speed on Apple Silicon has not been measured; each proxy records its speed so it can be.


## S.A.M. desktop and browser: one workspace

The desktop application is **S.A.M.** (`S.A.M.app` on disk).
Its main window renders the same authenticated, loopback-served web application used by browser
S.A.M. Projects, review, search, clips and cuts therefore use one UI implementation, API and
catalogue. The macOS application continues to own the host and background ingest services.
Browser workspace changes ship to both surfaces when the updated host is installed and each
surface reloads. Saved project and clip changes are read from the same host; transient navigation
and session cookies remain private to each surface. Existing views may need to refresh to see
changes made in another window; this does not introduce universal live collaborative editing.

Use **Studio > Open in Browser** for the browser workspace, **Studio > Reload Workspace** (Cmd-R)
to reload desktop, and **Studio > Host Controls** for native library diagnostics and administration.
Settings remain available in the macOS Settings window. Preserve `com.stradaxr.mam` and the existing
Application Support library on upgrade. Closing a workspace window leaves the host running;
quitting S.A.M. stops the local server used by both surfaces.

See `AGENTS.md` for the required parity policy. Media imports and proxy generation must not be
reimplemented in the WebKit wrapper. WebKit has separate browser cookies, so desktop uses the
same `/join` authentication flow instead of copying credentials from Chrome.
