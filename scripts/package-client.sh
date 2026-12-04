#!/bin/bash
# Reproducible host-distributed desktop client. SAM_NOTARY_PROFILE notarizes a signed installer.
set -euo pipefail
cd "$(dirname "$0")/.."
CLIENT_OUT="${1:-dist}"
CLIENT_DERIVED="${SAM_CLIENT_DERIVED:-build/client-package}"
if [ -n "${SAM_NOTARY_PROFILE:-}" ] && { [ -z "${SAM_SIGN_IDENTITY:-}" ] || [ -z "${SAM_INSTALLER_IDENTITY:-}" ]; }; then
  echo "Notarizing the client requires both Developer ID signing identities." >&2
  exit 2
fi
mkdir -p "$CLIENT_OUT"
xcodegen generate --quiet
xcodebuild -project "StradaXR A.I. MAM.xcodeproj" -scheme "S.A.M. Client" -configuration Release \
  -derivedDataPath "$CLIENT_DERIVED" CODE_SIGNING_ALLOWED=NO build > "$CLIENT_OUT/client-build.log" 2>&1
CLIENT_APP="$CLIENT_DERIVED/Build/Products/Release/S.A.M. Client.app"
xcodebuild -project "StradaXR A.I. MAM.xcodeproj" -scheme "StradaXR Ingest" -configuration Release \
  -derivedDataPath "$CLIENT_DERIVED" CODE_SIGNING_ALLOWED=NO build >> "$CLIENT_OUT/client-build.log" 2>&1
INGEST_APP="$CLIENT_DERIVED/Build/Products/Release/StradaXR Ingest.app"
for APP in "$CLIENT_APP" "$INGEST_APP"; do
  if [ -n "${SAM_SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$SAM_SIGN_IDENTITY" "$APP"
  else
    codesign --force --deep --sign - "$APP"
  fi
  codesign --verify --deep --strict "$APP"
done
CLIENT_PKG_ARGS=()
if [ -n "${SAM_INSTALLER_IDENTITY:-}" ]; then CLIENT_PKG_ARGS=(--sign "$SAM_INSTALLER_IDENTITY" --timestamp); fi
CLIENT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CLIENT_APP/Contents/Info.plist")
PACKAGE_STAGE=$(mktemp -d "$CLIENT_OUT/.sam-client-package.XXXXXX")
CLIENT_PACKAGE="$PACKAGE_STAGE/S.A.M-Client.pkg"
trap 'if [ -f "$CLIENT_PACKAGE" ]; then unlink "$CLIENT_PACKAGE"; fi; rmdir "$PACKAGE_STAGE"' EXIT
productbuild --component "$CLIENT_APP" /Applications --component "$INGEST_APP" /Applications --identifier com.stradaxr.sam.client.pkg --version "$CLIENT_VERSION" \
  ${CLIENT_PKG_ARGS[@]+"${CLIENT_PKG_ARGS[@]}"} "$CLIENT_PACKAGE"
if [ -n "${SAM_NOTARY_PROFILE:-}" ]; then
  result=$(xcrun notarytool submit "$CLIENT_PACKAGE" --keychain-profile "$SAM_NOTARY_PROFILE" --wait --output-format json)
  status=$(printf '%s' "$result" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')
  if [ "$status" != "Accepted" ]; then
    echo "Apple did not accept the client installer ($status)." >&2
    exit 1
  fi
  xcrun stapler staple "$CLIENT_PACKAGE"
  xcrun stapler validate "$CLIENT_PACKAGE"
fi
mv -f "$CLIENT_PACKAGE" "$CLIENT_OUT/S.A.M-Client.pkg"
printf 'Client package: %s/S.A.M-Client.pkg\n' "$CLIENT_OUT"
