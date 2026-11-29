#!/bin/bash
# Run as the SAM HOST desktop user at login.
set -eu

avid='/Applications/AvidNEXIS/AvidNEXISClientManager.app'
resolve='/Applications/DaVinci Resolve/DaVinci Resolve.app'
sam='/Applications/S.A.M.app'
uid=$(/usr/bin/id -u)

log() {
    printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S %Z')" "$*"
}

start_if_needed() {
    local bundle="$1" executable="$2"
    if /usr/bin/pgrep -U "$uid" -fx "$bundle/Contents/MacOS/$executable" >/dev/null; then
        return 0
    fi
    /usr/bin/open -g -a "$bundle"
}

start_when_available() {
    until start_if_needed "$1" "$2"; do
        sleep 10
    done
}

for bundle in "$avid" "$resolve" "$sam"; do
    if [[ ! -d "$bundle" ]]; then
        log "Startup app is missing: $bundle"
        exit 1
    fi
done

log "Starting Avid NEXIS Client Manager and waiting for ATMOS SAM and SAM_CACHE."
while true; do
    if ! start_if_needed "$avid" AvidNEXISClientManager; then
        sleep 10
        continue
    fi
    if /sbin/mount | /usr/bin/awk '
        $4 == "(AvidUnityISIS," {
            if ($1 == "ATMOS:SAM" && $3 == "/Volumes/SAM") sam = 1
            if ($1 == "ATMOS:SAM_CACHE" && $3 == "/Volumes/SAM_CACHE") cache = 1
        }
        END { exit !(sam && cache) }
    '; then
        break
    fi
    sleep 10
done

log "Verified ATMOS SAM and SAM_CACHE are mounted."
start_when_available "$resolve" Resolve
start_when_available "$sam" S.A.M
log "DaVinci Resolve and S.A.M. are running or have been requested to open."
