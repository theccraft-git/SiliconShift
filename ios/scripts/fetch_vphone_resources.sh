#!/bin/zsh
# Prints the vphone Contents/Resources directory the iOS app bundles.
# A complete local tree wins (VPHONE_RESOURCES, else ~/Documents/Coding/vphone).
# Otherwise this downloads the pinned VPhone.bundle release, which carries
# OpenAVB, OpenSEP, vphoned (iPhone) and vphoned-tvos (HomePod), the patch
# presets and the kernelcache recipes. Without those, device install fails
# looking for OpenAVB.bin.
# watchos-monolith is a SiliconShift preset in the app's built-in catalog.
# The upstream bundle ships watchos.plist, not watchos-monolith.plist.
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

# cloudOS 27.2 and watchOS 27 need the 3.4.6 recipes. The 2.19.0 bundle stays
# the source of OpenAVB, vphoned and the presets this tree already patches with.
RECIPE_VERSION=3.4.6
RECIPE_SHA256=32790a7b0fb2229936e15e27d6bbb79a1a28e3dc87f6f32e74afb50f402743f1
RECIPE_PATHS=(
    kernelcache_recipes/bases/27.2_24B119
    kernelcache_recipes/bases/watch_27.2_24S116
    kernelcache_recipes/donors/watch7c_27.2_24S116
    kernelcache_recipes/donors/vphone600_26.4_23E5207q
)

recipes_ready() {
    local r="$1" p
    for p in "${RECIPE_PATHS[@]}"; do
        [ -f "$r/$p/manifest.json" ] || return 1
    done
}

ensure_recipes() {
    local r="$1"
    recipes_ready "$r" && return 0
    mkdir -p "$IOS/deps"
    local zip="$IOS/deps/VPhone-$RECIPE_VERSION.zip"
    if [ ! -f "$zip" ] || [ "$(shasum -a 256 "$zip" | awk '{print $1}')" != "$RECIPE_SHA256" ]; then
        echo "fetching VPhone.bundle $RECIPE_VERSION for the 27.2 kernelcache recipes" >&2
        curl -fL --retry 3 -o "$zip" "https://github.com/Lakr233/vphone-cli/releases/download/$RECIPE_VERSION/VPhone-$RECIPE_VERSION.zip"
    fi
    local got
    got=$(shasum -a 256 "$zip" | awk '{print $1}')
    [ "$got" = "$RECIPE_SHA256" ] || { echo "VPhone-$RECIPE_VERSION.zip sha256 $got != $RECIPE_SHA256" >&2; exit 1; }
    local stage
    stage=$(mktemp -d "$IOS/deps/vphone-recipes.XXXXXX")
    ditto -xk "$zip" "$stage"
    local p
    for p in "${RECIPE_PATHS[@]}"; do
        [ -f "$r/$p/manifest.json" ] && continue
        mkdir -p "$r/$(dirname "$p")"
        rm -rf "$r/$p"
        cp -R "$stage/VPhone.bundle/Contents/Resources/$p" "$r/$p"
    done
    rm -rf "$stage"
    recipes_ready "$r" || { echo "VPhone.bundle $RECIPE_VERSION has no 27.2 kernelcache recipes" >&2; exit 1; }
}

if [ -n "${VPHONE_RESOURCES:-}" ]; then
    if complete "$VPHONE_RESOURCES"; then ensure_recipes "$VPHONE_RESOURCES"; echo "$VPHONE_RESOURCES"; exit 0; fi
    echo "VPHONE_RESOURCES=$VPHONE_RESOURCES is missing OpenAVB, OpenSEP, vphoned or the HomePod preset" >&2
    exit 1
fi

DEFAULT="$HOME/Documents/Coding/vphone/VPhone.bundle/Contents/Resources"
if complete "$DEFAULT"; then ensure_recipes "$DEFAULT"; echo "$DEFAULT"; exit 0; fi

DEST="$IOS/deps/VPhone.bundle"
RES="$DEST/Contents/Resources"
if complete "$RES"; then ensure_recipes "$RES"; echo "$RES"; exit 0; fi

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
ensure_recipes "$RES"
echo "$RES"
