#!/usr/bin/env bash
set -euo pipefail

# Resolve repository root regardless of current working directory
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Default settings
APP_NAME="GhosttyPro"
BUNDLE_ID="com.mitchellh.ghostty.pro"
CONFIGURATION="ReleaseLocal"
XCFRAMEWORK_TARGET="native"
SKIP_ZIG=0
NO_DMG=0
INSTALL=0
CLEAN=0
DEFAULT_LOCAL_SIGN_CERT="GhosttyPro Local Signing"
SIGN_IDENTITY="-"
SIGN_IDENTITY_EXPLICIT=0
OUTPUT_DIR="$REPO_ROOT/macos/build/dist"
DMG_PATH=""
VERSION=""

usage() {
  cat <<'EOF'
Usage: scripts/build-macos-release.sh [options]

Builds Ghostty in release mode and packages it as a standalone macOS app
(default: GhosttyPro.app / com.mitchellh.ghostty.pro) so it can coexist
side-by-side with an existing Ghostty.app installation.

Options:
  --app-name <name>       App bundle & display name (default: GhosttyPro)
  --bundle-id <id>        CFBundleIdentifier (default: com.mitchellh.ghostty.pro)
  --native                Single-arch build for current Mac (default, fastest)
  --universal             Universal Binary (arm64 + x86_64)
  --skip-zig              Skip Zig GhosttyKit.xcframework build (Swift-only rebuild)
  --configuration <cfg>   Xcode configuration: ReleaseLocal | Release | Debug (default: ReleaseLocal)
  --sign-identity <id>    Code signing identity (default: auto-detect "GhosttyPro Local Signing", else "-" ad-hoc)
  --version <ver>         Override CFBundleShortVersionString (default: parsed from build.zig.zon)
  --output-dir <dir>      Output directory (default: macos/build/dist)
  --dmg <path>            Custom .dmg output path
  --no-dmg                Skip .dmg generation, build <app-name>.app only
  --install               Copy built <app-name>.app to /Applications/<app-name>.app
  --clean                 Remove macos/build/<cfg> and previous output .app before building
  -h, --help              Show this help message

Examples:
  # Default fast native build + DMG (GhosttyPro.app)
  ./scripts/build-macos-release.sh

  # Build and install directly into /Applications/GhosttyPro.app
  ./scripts/build-macos-release.sh --install

  # Swift-only rebuild skipping Zig step
  ./scripts/build-macos-release.sh --skip-zig --no-dmg --install

  # Universal Binary DMG (arm64 + x86_64)
  ./scripts/build-macos-release.sh --universal
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

require_value() {
  local flag="$1"
  [[ $# -ge 2 && -n "$2" ]] || die "Missing value for $flag"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-name)
      require_value "$@"
      APP_NAME="$2"
      shift 2
      ;;
    --bundle-id)
      require_value "$@"
      BUNDLE_ID="$2"
      shift 2
      ;;
    --native)
      XCFRAMEWORK_TARGET="native"
      shift
      ;;
    --universal)
      XCFRAMEWORK_TARGET="universal"
      shift
      ;;
    --skip-zig)
      SKIP_ZIG=1
      shift
      ;;
    --configuration)
      require_value "$@"
      CONFIGURATION="$2"
      shift 2
      ;;
    --sign-identity)
      require_value "$@"
      SIGN_IDENTITY="$2"
      SIGN_IDENTITY_EXPLICIT=1
      shift 2
      ;;
    --version)
      require_value "$@"
      VERSION="$2"
      shift 2
      ;;
    --output-dir)
      require_value "$@"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --dmg)
      require_value "$@"
      DMG_PATH="$2"
      shift 2
      ;;
    --no-dmg)
      NO_DMG=1
      shift
      ;;
    --install)
      INSTALL=1
      shift
      ;;
    --clean)
      CLEAN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

# Validate inputs
[[ -n "$APP_NAME" ]] || die "--app-name must not be empty"
[[ "$APP_NAME" != */* ]] || die "--app-name must not contain '/'"
[[ -n "$BUNDLE_ID" ]] || die "--bundle-id must not be empty"

case "$CONFIGURATION" in
  ReleaseLocal|Release|Debug)
    ;;
  *)
    die "Invalid --configuration '$CONFIGURATION' (expected ReleaseLocal, Release, or Debug)"
    ;;
esac

# Default version from build.zig.zon if not provided
if [[ -z "$VERSION" ]]; then
  if [[ -f "$REPO_ROOT/build.zig.zon" ]]; then
    VERSION="$(sed -nE 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1 || true)"
  fi
  VERSION="${VERSION:-0.1}"
fi

# Entitlements matched to Xcode configuration
case "$CONFIGURATION" in
  ReleaseLocal)
    ENTITLEMENTS="$REPO_ROOT/macos/GhosttyReleaseLocal.entitlements"
    ;;
  Release)
    ENTITLEMENTS="$REPO_ROOT/macos/Ghostty.entitlements"
    ;;
  Debug)
    ENTITLEMENTS="$REPO_ROOT/macos/GhosttyDebug.entitlements"
    ;;
esac
[[ -f "$ENTITLEMENTS" ]] || die "Entitlements file not found: $ENTITLEMENTS"

# Locate zig & msgfmt when needed
find_zig() {
  if command -v zig >/dev/null 2>&1; then
    command -v zig
    return 0
  fi
  if [[ -x "$HOME/.local/bin/zig" ]]; then
    echo "$HOME/.local/bin/zig"
    return 0
  fi
  return 1
}

find_msgfmt_dir() {
  if command -v msgfmt >/dev/null 2>&1; then
    dirname "$(command -v msgfmt)"
    return 0
  fi
  local candidate
  for candidate in \
    "/opt/homebrew/opt/gettext/bin/msgfmt" \
    "/usr/local/opt/gettext/bin/msgfmt"; do
    if [[ -x "$candidate" ]]; then
      dirname "$candidate"
      return 0
    fi
  done
  local newest=""
  for candidate in /usr/local/Cellar/gettext/*/bin/msgfmt /opt/homebrew/Cellar/gettext/*/bin/msgfmt; do
    if [[ -x "$candidate" ]]; then
      newest="$candidate"
    fi
  done
  if [[ -n "$newest" ]]; then
    dirname "$newest"
    return 0
  fi
  return 1
}

APP_OUT="$OUTPUT_DIR/${APP_NAME}.app"
SRC_APP="$REPO_ROOT/macos/build/$CONFIGURATION/Ghostty.app"

if [[ "$CLEAN" -eq 1 ]]; then
  echo "==> Cleaning previous build artifacts..."
  rm -rf "$REPO_ROOT/macos/build/$CONFIGURATION" "$APP_OUT"
fi

# Step A: Build GhosttyKit.xcframework via Zig
if [[ "$SKIP_ZIG" -eq 0 ]]; then
  ZIG_BIN="$(find_zig)" || die "zig not found in PATH or $HOME/.local/bin/zig"
  MSGFMT_DIR="$(find_msgfmt_dir)" || die "msgfmt not found. Install gettext via: brew install gettext"

  if [[ "$CONFIGURATION" == "Debug" ]]; then
    ZIG_OPTIMIZE="Debug"
  else
    ZIG_OPTIMIZE="ReleaseFast"
  fi

  ZIG_PATH="$MSGFMT_DIR:$PATH"
  echo "==> [Step 1/4] Building GhosttyKit.xcframework ($ZIG_OPTIMIZE, target=$XCFRAMEWORK_TARGET)..."
  echo "    zig:    $ZIG_BIN"
  echo "    msgfmt: $MSGFMT_DIR/msgfmt"
  (
    cd "$REPO_ROOT"
    PATH="$ZIG_PATH" "$ZIG_BIN" build \
      -Doptimize="$ZIG_OPTIMIZE" \
      -Demit-macos-app=false \
      -Dxcframework-target="$XCFRAMEWORK_TARGET"
  )
else
  echo "==> [Step 1/4] Skipping Zig build (--skip-zig)"
  [[ -d "$REPO_ROOT/macos/GhosttyKit.xcframework" ]] || \
    die "macos/GhosttyKit.xcframework not found. Run without --skip-zig first."
fi

# Determine matching Xcode architectures
XCODE_ARCH_ARGS=()
ARCH_TAG=""

if [[ "$SKIP_ZIG" -eq 1 ]]; then
  LIBGHOSTTY_A=""
  for candidate in "$REPO_ROOT"/macos/GhosttyKit.xcframework/macos-*/libghostty*.a; do
    if [[ -f "$candidate" ]]; then
      LIBGHOSTTY_A="$candidate"
      break
    fi
  done
  [[ -n "$LIBGHOSTTY_A" ]] || die "Could not find libghostty*.a inside macos/GhosttyKit.xcframework"
  DETECTED_ARCHS="$(lipo -archs "$LIBGHOSTTY_A")"
  ARCH_COUNT="$(wc -w <<< "$DETECTED_ARCHS" | tr -d ' ')"
  if [[ "$ARCH_COUNT" -eq 1 ]]; then
    XCODE_ARCH_ARGS=(ONLY_ACTIVE_ARCH=YES ARCHS="$DETECTED_ARCHS")
    ARCH_TAG="$DETECTED_ARCHS"
  else
    XCODE_ARCH_ARGS=(ONLY_ACTIVE_ARCH=NO)
    ARCH_TAG="universal"
  fi
elif [[ "$XCFRAMEWORK_TARGET" == "native" ]]; then
  XCODE_ARCH_ARGS=(ONLY_ACTIVE_ARCH=YES)
  ARCH_TAG="$(uname -m)"
else
  XCODE_ARCH_ARGS=(ONLY_ACTIVE_ARCH=NO)
  ARCH_TAG="universal"
fi

if [[ -z "$DMG_PATH" ]]; then
  DMG_PATH="$OUTPUT_DIR/${APP_NAME}-${VERSION}-${ARCH_TAG}.dmg"
fi

# Step B: Build Ghostty.app via xcodebuild (do NOT override PRODUCT_NAME/PRODUCT_BUNDLE_IDENTIFIER
# globally so nested DockTilePlugin retains its expected bundle name and layout).
echo "==> [Step 2/4] Building Ghostty.app ($CONFIGURATION, arch=$ARCH_TAG)..."
env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
  xcodebuild \
    -project "$REPO_ROOT/macos/Ghostty.xcodeproj" \
    -scheme Ghostty \
    -configuration "$CONFIGURATION" \
    SYMROOT="$REPO_ROOT/macos/build" \
    "${XCODE_ARCH_ARGS[@]}" \
    build

[[ -d "$SRC_APP" ]] || die "Expected built app not found: $SRC_APP"

# Step C: Rebrand bundle to <APP_NAME>.app and re-sign inner-to-outer
echo "==> [Step 3/4] Packaging ${APP_NAME}.app ($BUNDLE_ID)..."
mkdir -p "$OUTPUT_DIR"
rm -rf "$APP_OUT"
ditto "$SRC_APP" "$APP_OUT"

PLIST_BUDDY="/usr/libexec/PlistBuddy"

plist_set() {
  local plist="$1"
  local key="$2"
  local value="$3"
  if ! "$PLIST_BUDDY" -c "Set :$key \"$value\"" "$plist" >/dev/null 2>&1; then
    "$PLIST_BUDDY" -c "Add :$key string \"$value\"" "$plist"
  fi
}

plist_set_if_exists() {
  local plist="$1"
  local key="$2"
  local value="$3"
  if "$PLIST_BUDDY" -c "Print :$key" "$plist" >/dev/null 2>&1; then
    "$PLIST_BUDDY" -c "Set :$key \"$value\"" "$plist"
  fi
}

APP_PLIST="$APP_OUT/Contents/Info.plist"
plist_set "$APP_PLIST" "CFBundleName" "$APP_NAME"
plist_set "$APP_PLIST" "CFBundleDisplayName" "$APP_NAME"
plist_set "$APP_PLIST" "CFBundleIdentifier" "$BUNDLE_ID"
plist_set "$APP_PLIST" "CFBundleShortVersionString" "$VERSION"

GIT_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || true)"
if [[ -n "$GIT_COMMIT" ]]; then
  plist_set "$APP_PLIST" "GhosttyCommit" "$GIT_COMMIT"
fi

plist_set_if_exists "$APP_PLIST" "NSServices:0:NSMenuItem:default" "New ${APP_NAME} Tab Here"
plist_set_if_exists "$APP_PLIST" "NSServices:1:NSMenuItem:default" "New ${APP_NAME} Window Here"

DOCK_PLUGIN="$APP_OUT/Contents/PlugIns/DockTilePlugin.plugin"
if [[ -d "$DOCK_PLUGIN" ]]; then
  DOCK_PLIST="$DOCK_PLUGIN/Contents/Info.plist"
  if [[ -f "$DOCK_PLIST" ]]; then
    plist_set "$DOCK_PLIST" "CFBundleIdentifier" "${BUNDLE_ID}.dock-tile"
    plist_set "$DOCK_PLIST" "CFBundleDisplayName" "${APP_NAME} Dock Tile Plugin"
  fi
fi

# Auto-detect local self-signed code signing certificate when not explicitly specified
if [[ "$SIGN_IDENTITY_EXPLICIT" -eq 0 ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -F "\"$DEFAULT_LOCAL_SIGN_CERT\"" >/dev/null 2>&1; then
    SIGN_IDENTITY="$DEFAULT_LOCAL_SIGN_CERT"
    echo "==> Auto-detected local signing certificate: $SIGN_IDENTITY"
  fi
fi

# Re-sign inner-to-outer (never use --deep when signing so Sparkle.framework keeps its XPC signature)
SIGN_EXTRA_ARGS=()
case "$SIGN_IDENTITY" in
  "Developer ID Application:"*|"Apple Development:"*)
    SIGN_EXTRA_ARGS+=(--timestamp)
    ;;
  *)
    SIGN_EXTRA_ARGS+=(--timestamp=none)
    ;;
esac

if [[ -d "$DOCK_PLUGIN" ]]; then
  echo "    Signing DockTilePlugin.plugin..."
  if [[ ${#SIGN_EXTRA_ARGS[@]} -gt 0 ]]; then
    codesign --force --sign "$SIGN_IDENTITY" "${SIGN_EXTRA_ARGS[@]}" "$DOCK_PLUGIN"
  else
    codesign --force --sign "$SIGN_IDENTITY" "$DOCK_PLUGIN"
  fi
fi

echo "    Signing ${APP_NAME}.app (entitlements: $(basename "$ENTITLEMENTS"), identity: $SIGN_IDENTITY)..."
if [[ ${#SIGN_EXTRA_ARGS[@]} -gt 0 ]]; then
  codesign --force --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" --options runtime "${SIGN_EXTRA_ARGS[@]}" "$APP_OUT"
else
  codesign --force --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" --options runtime "$APP_OUT"
fi

echo "    Verifying signature..."
codesign --verify --deep --strict "$APP_OUT"

# Step D: Create compressed DMG
if [[ "$NO_DMG" -eq 0 ]]; then
  echo "==> [Step 4/4] Creating DMG installer..."
  STAGING_DIR="$(mktemp -d)"
  trap 'rm -rf "$STAGING_DIR"' EXIT

  ditto "$APP_OUT" "$STAGING_DIR/${APP_NAME}.app"
  ln -s /Applications "$STAGING_DIR/Applications"

  mkdir -p "$(dirname "$DMG_PATH")"
  rm -f "$DMG_PATH"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH"
else
  echo "==> [Step 4/4] Skipping DMG creation (--no-dmg)"
fi

# Optional install into /Applications/<APP_NAME>.app (never touches /Applications/Ghostty.app)
if [[ "$INSTALL" -eq 1 ]]; then
  INSTALL_TARGET="/Applications/${APP_NAME}.app"
  echo "==> Installing to $INSTALL_TARGET..."
  rm -rf "$INSTALL_TARGET"
  ditto "$APP_OUT" "$INSTALL_TARGET"
fi

APP_SIZE="$(du -sh "$APP_OUT" | cut -f1 | tr -d ' ')"
APP_ARCHS="$(lipo -archs "$APP_OUT/Contents/MacOS/ghostty")"

echo ""
echo "=========================================="
echo " Build Complete: ${APP_NAME}"
echo "=========================================="
echo " App Path:      $APP_OUT ($APP_SIZE)"
echo " Bundle ID:     $BUNDLE_ID"
echo " Version:       $VERSION"
echo " Configuration: $CONFIGURATION"
echo " Architectures: $APP_ARCHS"
if [[ "$NO_DMG" -eq 0 ]]; then
  DMG_SIZE="$(du -sh "$DMG_PATH" | cut -f1 | tr -d ' ')"
  echo " DMG Path:      $DMG_PATH ($DMG_SIZE)"
fi
if [[ "$INSTALL" -eq 1 ]]; then
  echo " Installed To:  /Applications/${APP_NAME}.app"
fi
echo ""
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo " Note: This build uses ad-hoc signing ('-')."
  echo " If copied to another Mac and blocked by Gatekeeper, run:"
  echo "   xattr -cr \"/Applications/${APP_NAME}.app\""
  echo " Tip: To keep macOS Keychain '始终允许' across rebuilds, create a free local"
  echo " Code Signing certificate named '${DEFAULT_LOCAL_SIGN_CERT}' in Keychain Access;"
  echo " this script will automatically detect and sign with it."
fi
