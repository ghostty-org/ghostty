#!/bin/zsh
# Builds CEF 156 (the same version and commit as setup-cef.sh, 156.0.30+g6028375) with the media
# codecs Chrome has: H.264, AAC and MP3 (proprietary_codecs, ffmpeg_branding=Chrome). The prebuilt CEF
# that setup-cef.sh downloads leaves them out, so MP4 video and HLS do not play in the Chrome engine
# ("DEMUXER_ERROR_NO_SUPPORTED_STREAMS"). Then it puts the result where build.sh looks:
#   cef/build-cef-codecs.sh [work folder, default ~/code/cef-codecs]
# The one there before stays as ~/code/cef/cef156-prev-<date>.
# Needs Xcode, cmake, git-lfs (else V8 and other parts do not come down) and about 100 GB free.
# Takes hours: it runs niced with at most 8 build jobs. Build it on a spare Mac and copy
# ~/code/cef/cef156 to the build Mac.
set -e
W=${1:-$HOME/code/cef-codecs}
ROOT=${CEF_ROOT:-$HOME/code/cef}
NAME='cef_binary_156.0.30+g6028375+chromium-156.0.8078.96_macosarm64_minimal'
mkdir -p "$W" && cd "$W"
[ -d depot_tools ] || git clone -q https://chromium.googlesource.com/chromium/tools/depot_tools.git
[ -f automate.py ] || curl -sfL -o automate.py "https://raw.githubusercontent.com/chromiumembedded/cef/8078/tools/automate/automate-git.py"
mkdir -p shim
cat > shim/autoninja <<EOF
#!/bin/sh
exec "$W/depot_tools/autoninja" -j 8 "\$@"
EOF
chmod +x shim/autoninja
export PATH="$W/shim:$W/depot_tools:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
export GN_DEFINES="is_official_build=true proprietary_codecs=true ffmpeg_branding=Chrome chrome_pgo_phase=0"
export CEF_ARCHIVE_FORMAT=tar.bz2
nice -n 15 python3 automate.py \
  --download-dir="$W/download" --depot-tools-dir="$W/depot_tools" \
  --branch=8078 --checkout=6028375 \
  --arm64-build --no-debug-build --no-chromium-history \
  --minimal-distrib --minimal-distrib-only --no-distrib-docs --no-distrib-symbols \
  --build-target=cefsimple --build-log-file --force-build
# make_distrib.py (--allow-partial) copies the framework into Release/ only when cefclient.app was
# built, and this builds only cefsimple. So the distribution comes without Release/. Copy the
# framework from the build output the way make_distrib does (the framework's Versions/A).
SRC=$W/download/chromium/src
DIST=$SRC/cef/binary_distrib/$NAME
rm -rf "$DIST/Release" && mkdir -p "$DIST/Release"
ditto "$SRC/out/Release_GN_arm64/Chromium Embedded Framework.framework/Versions/A" \
  "$DIST/Release/Chromium Embedded Framework.framework"
rm -rf "$ROOT/cef156-new" && mkdir -p "$ROOT" && ditto "$DIST" "$ROOT/cef156-new"
mkdir -p "$ROOT/cef156-new/build"
(cd "$ROOT/cef156-new/build" && cmake -G "Unix Makefiles" -DPROJECT_ARCH=arm64 -DCMAKE_BUILD_TYPE=Release .. >/dev/null && nice make -j8 libcef_dll_wrapper >/dev/null)
[ -d "$ROOT/cef156" ] && mv "$ROOT/cef156" "$ROOT/cef156-prev-$(date +%Y%m%d-%H%M%S)"
mv "$ROOT/cef156-new" "$ROOT/cef156"
echo "CEF with H.264/AAC in $ROOT/cef156"
