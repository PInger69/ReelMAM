#!/bin/bash
set -euo pipefail
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
resolve_dir="/Library/Application Support/Blackmagic Design/DaVinci Resolve"
plugins_dir="$resolve_dir/Workflow Integration Plugins"
plugin_id="com.stradaxr.resolve.ingest"
sdk_module="$resolve_dir/Developer/Workflow Integrations/Examples/SamplePlugin/WorkflowIntegration.node"
test -r "$sdk_module" || { echo "Install the Resolve Studio workflow integration SDK on this Mac." >&2; exit 1; }
mkdir -p "$plugins_dir"
staging="$(mktemp -d "$plugins_dir/.strada-install.XXXXXX")"
trap 'rmdir "$staging" 2>/dev/null || true' EXIT
bundle="$staging/$plugin_id"
mkdir "$bundle"
install -m 644 "$repo_dir/Integrations/Resolve/"{assemble.js,hosted.js,index.html,main.js,manifest.xml,package.json,panel.css,panel.js,preload.js,timeline.js,workflow.js} "$bundle/"
cp -p "$sdk_module" "$bundle/WorkflowIntegration.node"
chmod 755 "$bundle"
if [[ -e "$plugins_dir/$plugin_id" ]]; then
    [[ "$(/usr/bin/xmllint --xpath 'string(/BlackmagicDesign/Plugin/Id)' "$plugins_dir/$plugin_id/manifest.xml")" == "$plugin_id" ]] || {
        echo "An existing installation has a different manifest: $plugins_dir/$plugin_id" >&2; exit 1;
    }
    mv "$plugins_dir/$plugin_id" "$staging/previous"
fi
if ! mv "$bundle" "$plugins_dir/$plugin_id"; then
    [[ ! -d "$staging/previous" ]] || mv "$staging/previous" "$plugins_dir/$plugin_id"
    exit 1
fi
if [[ -d "$staging/previous" ]]; then rm -rf "$staging/previous"; fi
echo "Installed StradaXR Ingest in $plugins_dir"
