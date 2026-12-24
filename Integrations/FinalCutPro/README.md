# Final Cut Pro workflow extension handoff

The shared editor helper can produce FCPXML for a workflow extension. It reads the selected MAM catalog and includes each selected video's verified editorial proxy and original as two media representations of one asset. The asset UID includes the permanent Strada asset ID. A subsequent delivery uses the same UID when the original's path changes.

Run the helper with the catalog and one or more selected asset IDs.

    stradaxr-editor fcpxml /path/to/Catalog.sqlite ASSET_ID [ASSET_ID ...]

The next Xcode target is a Final Cut Pro Workflow Extension embedded in StradaXR A.I. MAM. Its browser should show available proxies, allow the editor to drag the selected clips into an event as FCPXML, and send the updated asset resources when the originals come online. The existing standalone proxy-only XML export remains available.

Host acceptance requires Final Cut Pro and Apple's Workflow Extension SDK. Import two same-name clips with originals offline, edit in proxy playback, move the originals, and deliver FCPXML with the same UIDs. Verify the existing event clips resolve without duplicates, then render with original media and compare video and audio to an originals edit.

[Apple's workflow extension guide](https://developer.apple.com/documentation/professional-video-applications/building-a-workflow-extension) · [FCPXML media identity and relinking](https://developer.apple.com/documentation/professional-video-applications/asset)
