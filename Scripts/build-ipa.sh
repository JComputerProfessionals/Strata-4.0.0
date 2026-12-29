#!/bin/bash
# Builds Strata 4.0 + SideStore (with the sign-in fixes) into an IPA. macOS only.
#
#   bash Scripts/build-ipa.sh            build the IPA
#   bash Scripts/build-ipa.sh --check    only check that this Mac has what it needs
#   bash Scripts/build-ipa.sh --test     also run the sign-in retry tests first
#   bash Scripts/build-ipa.sh --clean    delete earlier downloads and build output first
#
# Downloads and build files go in ~/strata-build (change with STRATA_WORK=/some/path).
set -euo pipefail

SIDESTORE_COMMIT=6c257acf15ef95a47759aaf4ff73819d5305d03a   # the commit the patches were made for
OPENSSL_COMMIT=623c84da314e85363236507ca38a4bde65df21c3     # as pinned by Strata v4.0.0
LITEHOOK_COMMIT=a7e9f599d7f0b3d77008ad62bf10cb10dab6eca9    # as pinned by Strata v4.0.0
TESTED_XCODE=27.2

SRC="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${STRATA_WORK:-$HOME/strata-build}"
FIX="$SRC/SideStoreFix"
OUT="$SRC/dist/Strata-4.0-SideStoreFix+SideStore.ipa"
PB=/usr/libexec/PlistBuddy

CHECK=0; TEST=0; CLEAN=0
for arg in "$@"; do
    case "$arg" in
        --check) CHECK=1 ;;
        --test)  TEST=1 ;;
        --clean) CLEAN=1 ;;
        *) echo "Unknown option: $arg"; exit 2 ;;
    esac
done

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'printf "\n\033[31mThe build stopped at line %s. The message above says why.\033[0m\n" "$LINENO" >&2' ERR

step "Checking this Mac"
[ "$(uname -s)" = Darwin ] || die "This script only runs on macOS."
xcodebuild -version >/dev/null 2>&1 || die "Full Xcode is needed. Install it, open it once, then run:
  sudo xcode-select -s /Applications/Xcode.app
(use the real name of your Xcode app if it differs)"
XCODE="$(xcodebuild -version | awk 'NR==1{print $2}')"
echo "Xcode $XCODE"
[ "$XCODE" = "$TESTED_XCODE" ] || echo "Note: the patches were tested with Xcode $TESTED_XCODE. Other versions may fail to compile."
xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 || die "The iOS platform is missing. Run: xcodebuild -downloadPlatform iOS"
command -v brew >/dev/null || die "Homebrew is needed: https://brew.sh"
for tool in git curl zip unzip python3; do command -v "$tool" >/dev/null || die "Missing tool: $tool"; done
case "$SRC$WORK" in *" "*) die "Move this folder to a path without spaces (current: $SRC, work: $WORK).";; esac
FREE_GB=$(df -Pk "$HOME" | awk 'NR==2{print int($4/1048576)}')
echo "Free disk space: ${FREE_GB} GB"
[ "$FREE_GB" -ge 20 ] || echo "Note: under 20 GB free; the build may run out of space."
if [ "$CHECK" = 1 ]; then
    command -v ldid >/dev/null || echo "ldid is not installed yet; the build installs it."
    echo "Checks passed."; exit 0
fi
command -v ldid >/dev/null || brew install ldid

[ "$CLEAN" = 1 ] && rm -rf "$WORK"
mkdir -p "$WORK" "$SRC/dist"
rm -f "$OUT" "$OUT.sha256"

step "Getting SideStore and applying the fixes"
SS="$WORK/SideStore"
[ -d "$SS/.git" ] || git clone https://github.com/LiveContainer/SideStore "$SS"
git -C "$SS" cat-file -e "$SIDESTORE_COMMIT^{commit}" 2>/dev/null || git -C "$SS" fetch origin
git -C "$SS" checkout -f "$SIDESTORE_COMMIT"
git -C "$SS" submodule update --init --recursive --force
# Undo patches from an earlier run so they can be applied again.
git -C "$SS" clean -fdq
git -C "$SS/Dependencies/SideSign" clean -fdq
git -C "$SS" apply "$FIX/patches/SideStore.patch"
git -C "$SS/Dependencies/SideSign" apply "$FIX/patches/SideSign.patch"

if [ "$TEST" = 1 ]; then
    step "Testing the sign-in retry logic"
    swift test --package-path "$SS/Dependencies/SideSign"
fi

step "Building the patched SideStore (this takes a while)"
rm -rf "$SS/SideStore.ipa" "$SS/SideStore.xcarchive"
make -C "$SS" build fakesign ipa
[ -f "$SS/SideStore.ipa" ] || die "SideStore.ipa was not produced."

step "Preparing the Strata source"
APPSRC="$WORK/Strata"
rm -rf "$APPSRC"; mkdir -p "$APPSRC"
rsync -a --exclude dist --exclude .git "$SRC/" "$APPSRC/"

fetch_pinned() { # folder url commit
    local cache="$WORK/deps/$1"
    if [ "$(git -C "$cache" rev-parse HEAD 2>/dev/null || true)" != "$3" ]; then
        rm -rf "$cache"; git init -q "$cache"
        git -C "$cache" fetch --depth 1 "$2" "$3"
        git -C "$cache" checkout -q FETCH_HEAD
    fi
    rm -rf "$APPSRC/$1"; rsync -a --exclude .git "$cache/" "$APPSRC/$1/"
}
fetch_pinned OpenSSL  https://github.com/krzyzanowskim/OpenSSL "$OPENSSL_COMMIT"
fetch_pinned litehook https://github.com/LiveContainer/litehook "$LITEHOOK_COMMIT"
python3 "$APPSRC/Scripts/fetch-bundled-dependencies.py"

step "Building Strata"
cd "$APPSRC"
xcodebuild archive -project LiveContainer.xcodeproj -scheme LiveContainer \
    -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
    -archivePath archive -derivedDataPath "$WORK/DerivedData" CODE_SIGNING_ALLOWED=NO
APP="$APPSRC/archive.xcarchive/Products/Applications/LiveContainer.app"
[ -d "$APP" ] || die "The app was not produced."

step "Adding frame generation (not part of the Xcode project)"
xcrun --sdk iphoneos clang++ -arch arm64 -miphoneos-version-min=16.0 -dynamiclib \
    -fobjc-arc -std=c++17 -O3 -IVendor/MetalFG/Headers \
    FrameGeneration/StrataFrameGen.mm Vendor/MetalFG/Source/MetalFGWarper.mm Vendor/MetalFG/Source/TouchTracker.mm \
    -framework Foundation -framework UIKit -framework Metal -framework QuartzCore -framework CoreGraphics \
    -install_name @rpath/StrataFrameGen.dylib -o "$APP/Frameworks/StrataFrameGen.dylib"
mkdir -p "$APP/ThirdPartyLicenses"
cp Vendor/MetalFG/LICENSE "$APP/ThirdPartyLicenses/MetalFG.txt"
cp "$FIX/LICENSE-BariStore" "$APP/ThirdPartyLicenses/BariStore.txt"

plist_set() { # key type value
    $PB -c "Set :$1 $3" "$APP/Info.plist" 2>/dev/null || $PB -c "Add :$1 $2 $3" "$APP/Info.plist"
}
plist_set GCSupportsGameMode bool true
plist_set LSSupportsGameMode bool true
plist_set LSApplicationCategoryType string public.app-category.games

step "Putting the patched SideStore into Strata"
scheme=LiveContainer archive_path=archive SIDESTORE_IPA="$SS/SideStore.ipa" bash -e .github/build_github.sh

step "Using the JIT helper from StrataJIT.ipa, unchanged"
rm -rf Payload/LiveContainer.app/PlugIns/JITHelper.appex
cp -R "$FIX/JITHelper.appex" Payload/LiveContainer.app/PlugIns/JITHelper.appex
chmod +x Payload/LiveContainer.app/PlugIns/JITHelper.appex/ShareExtension

step "Signing with placeholder signatures (your sideloader re-signs)"
P=Payload/LiveContainer.app
for fw in "$P"/Frameworks/*.framework; do
    name="$(basename "$fw" .framework)"
    case "$name" in CydiaSubstrate|SideStoreApp) continue ;; esac
    ldid -S "$fw/$name"
done
for lib in "$P"/Frameworks/*.dylib; do ldid -S "$lib"; done
# JITHelper is left out so that it stays byte for byte as copied.
for ext in LaunchAppExtension LiveProcess ShareExtension LiveWidgetExtension; do
    bin="$($PB -c 'Print :CFBundleExecutable' "$P/PlugIns/$ext.appex/Info.plist")"
    ldid -S"$FIX/entitlements/$ext.plist" "$P/PlugIns/$ext.appex/$bin"
done
ldid -S"$FIX/entitlements/LiveContainer.plist" "$P/LiveContainer"

step "Checking and packaging"
diff -r "$FIX/JITHelper.appex" "$P/PlugIns/JITHelper.appex" || die "The JIT helper was changed."
grep -aq SignInFailover "$P/Frameworks/SideStoreApp.framework/SideStore" \
    || die "The packed SideStore is not the patched one."
for need in Frameworks/StrataFrameGen.dylib Frameworks/SideStoreSupport.framework \
            PlugIns/LiveProcess.appex PlugIns/JITHelper.appex BundledRuntime/LiveExec32.ipa; do
    [ -e "$P/$need" ] || die "Missing from the app: $need"
done
zip -qry "$OUT" Payload -x "._*" -x "*.DS_Store" -x "__MACOSX"
(cd "$(dirname "$OUT")" && shasum -a 256 "$(basename "$OUT")" > "$(basename "$OUT").sha256")

step "Done"
echo "IPA: $OUT"
open -R "$OUT" || true
