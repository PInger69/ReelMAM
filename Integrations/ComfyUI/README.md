# S.A.M. visual search

Editors open the S.A.M. browser from their studio invite. On the host Mac, **Open S.A.M. in Browser** starts a separate authenticated loopback session. The Mac app needs to stay open. The public listener and its grants are configured under **Settings → Remote Sharing**.

## Set up the visual worker

Install Comfy Desktop with an Apple silicon instance. For a worker on the S.A.M. host, use `--listen 127.0.0.1 --port 8188`. For a separate worker, use `--listen <worker-private-IP> --port 8188`, substituting the worker’s assigned LAN or private VPN address. Limit access to the S.A.M. host on that network. The instance used on Mini 1 is ComfyUI 0.46.2 with PyTorch 2.12.1 and Transformers 5.20.2. Then run the following command from this directory.

```sh
./install.sh
```

For an instance in another directory, pass the absolute path to the ComfyUI directory containing `main.py`. The installer fetches OpenAI CLIP ViT-B/32 at a pinned revision and checks the model weights against their SHA-256. Restart the instance after installation.

On the studio Mac, open **S.A.M. Studio Host → Settings → Remote Sharing → S.A.M. visual search**. Enter the worker’s HTTP or HTTPS origin, including any nonstandard port, under **Private ComfyUI address**. Use a private numeric IP or localhost. Choose **Test & Apply**. Both Strada nodes must return the expected model ID and normalized embedding for a generated test frame and phrase before S.A.M. switches. A failed check preserves the active address. You can return to the local worker by testing and applying `http://127.0.0.1:8188` when that instance is running.

S.A.M. sends sampled JPEG frames and query text to the worker. The worker does not need a NEXIS mount. Project data, media registrations, the visual index and the public browser address stay on the S.A.M. host. Migration of S.A.M. itself is a separate operation.

## Index and search

S.A.M. checks the Studio Library and each project for ready proxies in their configured proxy folders. It verifies the selected proxy against the catalog record, prefers a Remote HEVC proxy and samples the media at two-second intervals. The host rotates between catalogs in batches and checks again in about 30 seconds when caught up. ComfyUI runs fixed image and text embedding graphs on the selected worker. S.A.M. stores the model ID, proxy and source revision, frame, thumbnail and normalized 512-dimensional vector in the catalog that owns the clip. Committed batches resume after a restart. Only completed clip generations are searchable. A proxy replacement is checked and indexed again. Each sample uses a source-relative frame so the player seeks to the matching moment even with a large camera start timecode.

Open a project's clips and search footage in the browser or desktop workspace. **Visual matches** shows ranked frames from that project above ordinary catalog text results. Click a thumbnail to play two seconds from the indexed frame, or the remaining footage if the clip ends sooner. **Replay match** repeats that excerpt. **Open full clip** opens the regular player. If a browser requires another gesture for sound, choose **Play match**. Bins and shoot-day filters apply to both searches. Project membership controls who can search and see results. The server checks proxy eligibility and file revision before returning thumbnails. Rate, scene coverage and retrieval accuracy need evaluation on each production.

The pilot scans vectors for cosine similarity in SQLite-backed sample rows. It returns up to 24 moments, up to three per clip. It uses an initial 0.20 cosine floor, which is a tuning threshold rather than a probability. Sub-two-second appearances and motion between samples can be missed. The benchmark fixture is an illustrated 18-second clip with three scenes.

## Finding a person

In a project, open **Face Detection**. **Save appearance** on an Unknown portrait labels that one sampled sighting and checks other appearances against confirmed references. Under **Named**, use **Review appearances** to filter by clip filename and confirm or correct individual sightings. **New reference clips** shows one indexed portrait from each clip that still lacks a usable confirmed reference for the selected person. Choose the cast member you recognize and save the appearance. **Test confirmed examples** breaks out results by person so a single-clip reference is visible as untestable. The **Rename or merge entire group** disclosure applies to every sighting in the group. Legacy cast labels remain searchable. The recognition trial starts with references explicitly confirmed by an operator.

Install the SFace node on the configured private ComfyUI worker with `./install-face.sh`. Optional arguments are the ComfyUI directory and its Python executable. The installer verifies the model file, installs its license alongside the weights and adds the fixed StradaFaceEmbedding output node. Restart the worker after installation. The SFace model comes from [OpenCV Zoo](https://github.com/opencv/opencv_zoo/tree/main/models/face_recognition_sface).

The host samples verified proxies about every two seconds. Apple Vision finds faces and groups unnamed portraits for browsing. For recognition, the host finds five landmarks in each eligible portrait and sends the JPEG and landmarks to the private worker in batches of up to eight. The worker aligns each face and returns a normalized 128-value SFace print. The project stores model- and revision-specific results. Portraits with unusable landmarks are skipped. A worker interruption can be retried from the review panel.

**Review possible matches** ranks Unknown and previously named appearances against up to 24 confirmed references per person across clips. Initial trial cutoffs are 0.45 cosine similarity with a lead of 0.06 over the next person. A confirmed person appearing elsewhere in the same frame rules out a match. **Review cast labels** surfaces disagreements across the project, with one example per clip in each set of suggestions. The clip inspector also links to a review for the selected clip. A proposed change to an existing label requires usable confirmed references for both people. Each card shows the existing and proposed names. Confirming labels that one sighting and makes it a reference. Dismissing a suggestion keeps its existing label. **Test confirmed examples** reports correct, wrong and missed matches on the sampled references while excluding every reference from the same clip as the query. Examples lacking a same-person reference and a competing identity in other clips count as insufficient. Results depend on the operator's labels and footage.

Editors search for a saved name in **Search footage**. Each portrait counts distinct clips. The clip inspector lists each cast member once, with a timecode that plays up to two seconds from the first detected frame. The Mini retains face samples for matching. Under **Tags**, an object seen in separate recorded time ranges has a preview for each range. Attributing an action such as putting away a guitar to a named person requires its own timed annotation. Very brief appearances can fall between samples. Angle changes, small faces and lookalikes may produce missed or incorrect matches.

## Cast bins and dialogue

In the browser choose **Cast bins** and add each required named person. Press **Enter** after a query such as **Find me all clips with both Alex and Jordan** to open the same view. Membership and timecoded transcript refinement run on the host’s local SQLite index, independently of ComfyUI. Add a spoken phrase, an optional labelled speaker, or filename/reel/notes filters. The studio browser can save a cast rule as a shared bin. A clip still qualifies when its cast appear in different shots.

## Integration test

On macOS with FFmpeg, Pillow and the worker installed, generate the fixture with `python3 Tests/VisualSearch/make_fixture.py <scratch-directory>` from the repository root. Set `SAM_TEST_MEDIA` to the generated C0001.mov and run `swift test --filter VisualSearchTests`. Set `SAM_TEST_COMFY_ENDPOINT` to exercise a nondefault private worker. For the browser round trip also set `SAM_TEST_INVITE` to a fresh scratch-directory/test.invite. While the test server is listening, run `node Tests/VisualSearch/browser.cjs <scratch-directory>` with Playwright and Chrome installed. The test checks visual retrieval, persistent indexing, browser seeking, scoped results, protected routes and stale proxies.

[Model card](https://huggingface.co/openai/clip-vit-base-patch32) · [ComfyUI queue and history API](https://docs.comfy.org/development/comfyui-server/comms_routes)
