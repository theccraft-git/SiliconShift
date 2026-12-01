#!/bin/zsh
# Prints the vphone Contents/Resources directory the iOS app bundles.
# A complete local tree wins (VPHONE_RESOURCES, else ~/Documents/Coding/vphone).
# Otherwise this downloads the pinned VPhone.bundle release, which carries
# OpenAVB, OpenSEP, vphoned (iPhone) and vphoned-tvos (HomePod), the patch
# presets and the kernelcache recipes. Without those, device install fails
# looking for OpenAVB.bin.
set -e
IOS="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VPHONE_VERSION:-2.19.0}"
SHA256="${VPHONE_SHA256:-0a4a7c467e3907e08cb7bb476389598e9e30386568c1ebca4ba4b3fd9070fedb}"

complete() {
    local r="$1"
    [ -f "$r/OpenAVB/OpenAVB.bin" ] && [ -f "$r/OpenSEP/OpenSEP.bin" ] \
        && [ -f "$r/guest-resources/vphoned" ] && [ -f "$r/guest-resources/vphoned-tvos" ] \
        && [ -d "$r/kernelcache_recipes/bases" ] \
        && [ -f "$r/patches_presets/homepod-mini.plist" ] && [ -f "$r/patches_presets/standard.plist" ]
}

if [ -n "${VPHONE_RESOURCES:-}" ]; then
    if complete "$VPHONE_RESOURCES"; then echo "$VPHONE_RESOURCES"; exit 0; fi
    echo "VPHONE_RESOURCES=$VPHONE_RESOURCES is missing OpenAVB, OpenSEP, vphoned or the HomePod preset" >&2
    exit 1
fi

DEFAULT="$HOME/Documents/Coding/vphone/VPhone.bundle/Contents/Resources"
if complete "$DEFAULT"; then echo "$DEFAULT"; exit 0; fi

DEST="$IOS/deps/VPhone.bundle"
RES="$DEST/Contents/Resources"
if complete "$RES"; then echo "$RES"; exit 0; fi

echo "fetching VPhone.bundle $VERSION" >&2
mkdir -p "$IOS/deps"
ZIP="$IOS/deps/VPhone-$VERSION.zip"
curl -fL --retry 3 -o "$ZIP" "https://github.com/Lakr233/vphone-cli/releases/download/$VERSION/VPhone-$VERSION.zip"
got=$(shasum -a 256 "$ZIP" | awk '{print $1}')
[ "$got" = "$SHA256" ] || { echo "VPhone-$VERSION.zip sha256 $got != $SHA256" >&2; exit 1; }
STAGE=$(mktemp -d "$IOS/deps/vphone.XXXXXX")
ditto -xk "$ZIP" "$STAGE"
rm -rf "$DEST"
mv "$STAGE/VPhone.bundle" "$DEST"
rm -rf "$STAGE"
complete "$RES" || { echo "VPhone.bundle $VERSION has no usable Resources" >&2; exit 1; }
echo "$RES"
