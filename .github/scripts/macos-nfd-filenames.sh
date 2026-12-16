#!/usr/bin/env bash
#
# Rename every file and directory under a macOS app bundle's Resources
# so that its name is in decomposed Unicode (NFD).
#
# Usage: macos-nfd-filenames.sh path/to/Ghostty.app
#
# This must run before the app is code signed. The signature seals each
# resource by its file name, byte for byte. When a user drags the app out
# of the DMG, Finder writes names containing accented characters in NFD,
# whatever form they had in the image, so a precomposed (NFC) name like
# "Wixárika" no longer matches the seal and Gatekeeper reports the app as
# damaged. Some bundled theme names have such characters. Storing every
# name in NFD up front leaves Finder nothing to change. Other copy tools
# (ditto, rsync, Sparkle) keep the bytes as they are, so they are
# unaffected. Theme lookup is unaffected too, since APFS matches names
# regardless of normalization.
#
# The conversion uses macOS iconv's UTF-8-MAC encoding, which is the same
# decomposition Finder applies.

set -euo pipefail

app="${1:?usage: $0 path/to/App.app}"
resources="$app/Contents/Resources"
[ -d "$resources" ] || {
  echo "no Resources directory in $app" >&2
  exit 1
}

renamed=0

# -depth visits a directory's contents before the directory itself, so a
# renamed parent never invalidates a path still waiting in the list. Only
# names with a non-ASCII byte can change, and LC_ALL=C makes the pattern
# match bytes rather than characters.
while IFS= read -r -d '' path; do
  dir=$(dirname "$path")
  name=$(basename "$path")
  nfd=$(printf '%s' "$name" | iconv -f UTF-8 -t UTF-8-MAC)
  [ "$name" = "$nfd" ] && continue

  # APFS treats the two forms as the same name, so rename through a
  # temporary name to be sure the new form is what gets stored.
  tmp="$dir/.nfd-rename.$$"
  mv "$path" "$tmp"
  mv "$tmp" "$dir/$nfd"
  echo "decomposed: ${path#"$resources"/}"
  renamed=$((renamed + 1))
done < <(LC_ALL=C find "$resources" -depth -mindepth 1 -name '*[! -~]*' -print0)

echo "renamed $renamed file names to NFD"
