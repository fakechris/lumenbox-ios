#!/bin/bash
# Run on the exact archive being distributed, not on a rebuild of its sources.
set -euo pipefail
umask 077
archive=${1:?expected xcarchive}
root=${2:?expected private symbol directory}
app="$archive/Products/Applications/LumenBox.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$app/Info.plist")
channel=$(plutil -extract ReleaseChannel raw "$app/Info.plist")
[[ "$version" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$ && "$build" =~ ^[0-9]{1,20}$ ]]
[[ "$channel" =~ ^(appstore|testflight|dev)$ ]]
destination="$root/$version/$build/$channel"
mkdir -p "$destination"
for image in "$app/LumenBox" "$app"/PlugIns/*.appex/*; do
    if [[ "$image" != "$app/LumenBox" ]]; then
        bundle=$(dirname "$image")
        [[ "$(basename "$image")" == "$(basename "$bundle" .appex)" ]] || continue
    fi
    symbols="$archive/dSYMs/$(basename "$(dirname "$image")").dSYM"
    ids=$(xcrun dwarfdump --uuid "$image" | awk '{print $2, $3}' | sort)
    [[ -n "$ids" && "$ids" == "$(xcrun dwarfdump --uuid "$symbols" | awk '{print $2, $3}' | sort)" ]]
    uuid=$(awk 'NR == 1 {print $1}' <<<"$ids")
    mkdir -p "$destination/$uuid"
    ditto "$symbols" "$destination/$uuid/$(basename "$symbols")"
    printf '%s\n' "$ids" > "$destination/$uuid/UUIDs"
done
