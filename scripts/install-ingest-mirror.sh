#!/bin/bash
set -euo pipefail

signing_identity="${1:?Pass the Developer ID Application signing identity.}"
tools_dir="$(cd "$(dirname "$0")" && pwd)"
station="$HOME/Library/Application Support/StradaXR Ingest"
app="$station/StradaXR NEXIS Mirror.app"
plist="$HOME/Library/LaunchAgents/com.stradaxr.ingest.mirror.plist"
domain="gui/$(id -u)"
service="$domain/com.stradaxr.ingest.mirror"
test -f "$station/Ingest Station.json"

scratch="$(mktemp -d "$station/.mirror-install.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
staged="$scratch/StradaXR NEXIS Mirror.app"
mkdir -p "$staged/Contents/MacOS" "$staged/Contents/Resources" "$(dirname "$plist")"
cp "$tools_dir/stradaxr-ingest-mirror.py" "$staged/Contents/Resources/"
/usr/bin/xcrun swiftc -O "$tools_dir/ingest-mirror-main.swift" -o "$staged/Contents/MacOS/StradaXR NEXIS Mirror"

/usr/bin/python3 - "$staged" "$app" "$scratch/agent.plist" <<'PY'
import plistlib, sys
from pathlib import Path

staged, installed, agent = map(Path, sys.argv[1:])
with (staged / "Contents/Info.plist").open("wb") as stream:
    plistlib.dump({
        "CFBundleIdentifier": "com.stradaxr.ingest.mirror",
        "CFBundleName": "StradaXR NEXIS Mirror",
        "CFBundleExecutable": "StradaXR NEXIS Mirror",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "LSUIElement": True,
        "NSNetworkVolumesUsageDescription": "Copy and verify ingest batches on NEXIS SAM.",
        "NSRemovableVolumesUsageDescription": "Read verified batches from the desktop ingest drives.",
    }, stream)
with agent.open("wb") as stream:
    plistlib.dump({
        "Label": "com.stradaxr.ingest.mirror",
        "ProgramArguments": ["/usr/bin/open", "-g", "-a", str(installed)],
        "RunAtLoad": True,
        "StartInterval": 60,
    }, stream)
PY
/usr/bin/codesign --force --options runtime --timestamp --sign "$signing_identity" "$staged"
/usr/bin/codesign --verify --deep --strict "$staged"
/usr/bin/plutil -lint "$scratch/agent.plist"

if /usr/bin/pgrep -fx "$app/Contents/MacOS/StradaXR NEXIS Mirror" >/dev/null; then
    echo "Quit the NEXIS mirror when its current batch finishes, then run the installer again." >&2
    exit 1
fi
if /bin/launchctl print "$service" >/dev/null 2>&1; then
    /bin/launchctl bootout "$service"
fi
if [[ -e "$app" ]]; then
    backup="$(mktemp -d "$station/Mirror Backup.XXXXXX")"
    mv "$app" "$backup/"
fi
mv "$staged" "$app"
install -m 600 "$scratch/agent.plist" "$plist"
/bin/launchctl bootstrap "$domain" "$plist"
