#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$PWD/.build/clang-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" dist
swift build -c release --product DBBrewServer -Xswiftc -Osize
bin="$(swift build -c release --show-bin-path)"
stage="$(mktemp -d "$PWD/.build/package.XXXXXXXX")"
app="$stage/DB Brew Server.app"
archive="$stage/DB-Brew-Server.zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"

plutil -lint Scripts/Info.plist
cp Scripts/Info.plist "$app/Contents/Info.plist"
guard="$app/Contents/Helpers/DBBrewGuard"
strip -x -o "$guard" "$bin/DBBrewGuard"
chmod 755 "$guard"
codesign --force --sign - --options runtime --timestamp=none "$guard"
codesign --verify --strict "$guard"
helper="$app/Contents/Helpers/com.coderyee.DBBrewServer.PortHelper"
xcrun clang -mmacosx-version-min=13.0 -Os -fblocks -Wall -Wextra -Werror \
    -ISources/PortClient/include -c Scripts/PortHelper.c -o "$stage/PortHelper.o"
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -parse-as-library -Osize \
    Scripts/HostsHelper.swift Sources/BrewCore/ManagedHosts.swift "$stage/PortHelper.o" \
    -framework Security -framework CoreFoundation -o "$helper"
strip -x "$helper"
codesign --force --sign - --options runtime --timestamp=none "$helper"
codesign --verify --strict "$helper"
"$helper" --self-test
digest="$(/usr/bin/shasum -a 256 "$helper" | awk '{print $1}')"
plutil -insert DBBrewPortHelperSHA256 -string "$digest" "$app/Contents/Info.plist"
swift Scripts/Icon.swift "$app/Contents/Resources/AppIcon.icns"
strip -x -o "$app/Contents/MacOS/DBBrewServer" "$bin/DBBrewServer"
chmod 755 "$app/Contents/MacOS/DBBrewServer"
codesign --force --sign - --options runtime --timestamp=none "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/DBBrewServer" --verify-port-bundle
ditto -c -k --norsrc --noextattr --keepParent "$app" "$archive"

# Count file contents in decimal bytes, including the signature, before publishing either artifact.
app_bytes="$(find "$app" -type f -exec stat -f '%z' {} + | awk '{sum+=$1} END{printf "%.0f", sum}')"
zip_bytes="$(stat -f '%z' "$archive")"
printf 'DB Brew Server.app  %s bytes\nDB-Brew-Server.zip  %s bytes\n' "$app_bytes" "$zip_bytes"
if (( app_bytes >= 10000000 || zip_bytes >= 10000000 )); then
    echo "Release exceeds the size budget. The app and ZIP must each be under 10 MB." >&2
    exit 1
fi

# Preserve the previous pair in the build directory, without touching unrelated dist files.
for artifact in "$app" "$archive"; do
    output="dist/${artifact##*/}"
    if [[ -e "$output" || -L "$output" ]]; then
        mv "$output" "$stage/previous-${artifact##*/}"
    fi
    mv "$artifact" "$output"
done
