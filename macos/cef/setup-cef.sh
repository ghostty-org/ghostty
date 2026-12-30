#!/bin/sh
# One-time setup on a build Mac for the Chrome engine (outside the repo, not in git):
#   1. CEF's binary distribution for macOS arm64 into ~/code/cef/cef156, checked by its SHA-1,
#      and its libcef_dll_wrapper built with cmake. This prebuilt CEF has no H.264/AAC, so MP4
#      video does not play; the app Switchboard ships uses build-cef-codecs.sh's CEF instead
#      (same version and API, put in the same place; this step then leaves it alone).
#   2. The 1Password extension from the Chrome Web Store, unpacked, with the store's public key
#      in its manifest (so its ID is the store's, aeblfdkhhhdcdjpifhhbdiojplfjncoa).
# Then build.sh puts both into a built app. Needs cmake (brew install cmake).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=${CEF_ROOT:-$HOME/code/cef}
NAME='cef_binary_156.0.30+g6028375+chromium-156.0.8078.96_macosarm64_minimal'
SHA1=6393d8a838d3b29f6b6939b970b5931dde2082aa
mkdir -p "$ROOT/dl"
if [ ! -f "$ROOT/cef156/build/libcef_dll_wrapper/libcef_dll_wrapper.a" ]; then
  F="$ROOT/dl/$NAME.tar.bz2"
  [ -f "$F" ] || curl -sfL -o "$F" "https://cef-builds.spotifycdn.com/$(python3 -I -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))' "$NAME.tar.bz2")"
  echo "$SHA1  $F" | shasum -c -
  rm -rf "$ROOT/cef156" "$ROOT/$NAME"
  tar xjf "$F" -C "$ROOT"
  mv "$ROOT/$NAME" "$ROOT/cef156"
  mkdir -p "$ROOT/cef156/build"
  (cd "$ROOT/cef156/build" && cmake -G "Unix Makefiles" -DPROJECT_ARCH=arm64 -DCMAKE_BUILD_TYPE=Release .. >/dev/null && make -j8 libcef_dll_wrapper >/dev/null)
fi
EXT=$ROOT/ext
if [ ! -f "$EXT/1password/manifest.json" ]; then
  mkdir -p "$EXT"
  curl -sfL -o "$EXT/1password.crx" "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=156.0.8078.96&acceptformat=crx2,crx3&x=id%3Daeblfdkhhhdcdjpifhhbdiojplfjncoa%26uc"
  KEY=$(python3 -I "$HERE/crxkey.py" "$EXT/1password.crx" aeblfdkhhhdcdjpifhhbdiojplfjncoa)
  rm -rf "$EXT/1password" && mkdir -p "$EXT/1password"
  unzip -q -o "$EXT/1password.crx" -d "$EXT/1password" 2>/dev/null || true
  rm -rf "$EXT/1password/_metadata"
  KEY="$KEY" python3 -I -c "import json,os,sys; p=sys.argv[1]; m=json.load(open(p)); m['key']=os.environ['KEY']; json.dump(m,open(p,'w'),indent=1)" "$EXT/1password/manifest.json"
fi
echo "CEF in $ROOT/cef156, 1Password in $EXT/1password"
