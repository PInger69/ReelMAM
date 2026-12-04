# S.A.M. project media in DaVinci Resolve Studio

## Connect on SAM HOST

If you sign in as the studio administrator on SAM HOST, open a project you own and choose **Connect Resolve Panel** in the project sidebar. Use that local link for finishing.

In the studio owner workspace without individual sign-in, follow these steps.

1. In S.A.M., open the project and choose **Settings → Project Settings**.
2. Under **Connect Resolve Panel**, select **Create Resolve Panel Link** and copy the link. It works on SAM HOST for eight hours.
3. Open the editing project in Resolve Studio. Choose **Workspace → Workflow Integrations → StradaXR Ingest**.
4. Choose **Connect to S.A.M.**, paste the link, and connect. The panel shows the paired project's available editorial proxies and imported clips linked to that project.

## Connect on an editor’s Mac

1. Open the S.A.M. desktop client and sign into the studio's HTTPS address. Open a project where you have editor access.
2. Choose **Connect Resolve Panel** in the project sidebar, then **Copy Link**.
3. In your Resolve Studio project, open **Workspace → Workflow Integrations → StradaXR Ingest**. Choose **Connect to S.A.M.**, paste the link, and connect.
4. Select the clips and choose **Import Proxies**. Resolve uses the downloaded files on your Mac. To pull in later S.A.M. tags, choose **Refresh → Sync Review Marks**.

The link is private and lasts at most eight hours. It authorizes only the selected project and expires when you sign out of the originating S.A.M. session. Pair again when you change projects. On SAM HOST, the local link also allows the panel to verify and reconnect originals for finishing.

## Edit and finish

1. Mark takes, use decisions, footage types, and priorities in S.A.M. Select the clips in the connected Resolve panel and choose **Import Proxies**. The panel imports into the selected Resolve bin and records the S.A.M. project, clip and proxy revision with each imported item.
2. Choose **Refresh**, then **Sync Review Marks**, to update selected imported clips with current markers, notes, ratings and editorial decisions. Editor-owned cues retain their positions.
3. If the project has a saved cut, select the cut and choose **Create Resolve Timeline**. The panel imports any required verified proxies, then checks the placed source and record ranges.
4. On SAM HOST, choose **Verify Original** to check the original's registered identity. Choose **Reconnect Originals** to link the verified original to the existing Media Pool item. **Prefer Originals** and **Prefer Proxies** control project playback. Confirm the camera originals are online for the final render.
5. Save the Resolve project. **Export Resolve Timeline** writes the active timeline as a native `.drt` with a JSON summary of supported edits and S.A.M. bindings.

Clips imported with a panel version that predated project pairing can be imported again from their authorized S.A.M. project to establish the new binding.

## Install on macOS

Run [the installer](../../scripts/install-resolve-panel.sh) from the repository on a Mac with the DaVinci Resolve Studio Workflow Integration SDK. Use **Workspace → Workflow Integrations → StradaXR Ingest** to reopen the updated panel. Restart Resolve after a first installation so it discovers the menu entry.

The studio's remote media service and HTTPS configuration are covered in the [remote access guide](../../docs/remote-access.md).
