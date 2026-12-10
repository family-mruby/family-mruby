#!/bin/bash
# Copy what the installer stages from fmruby-core/build into $1 (run in fmruby-core):
# flasher_args.json and every file it flashes (the P4 boards add font_ja.bin).
set -euo pipefail
dest="$1"
mkdir -p "$dest"
# The staging script derives every flash offset from this file
cp build/flasher_args.json "$dest/"
python3 -c 'import json, sys; print("\n".join(json.load(open(sys.argv[1]))["flash_files"].values()))' \
  build/flasher_args.json | while read -r f; do
  mkdir -p "$dest/$(dirname "$f")"
  cp "build/$f" "$dest/$f"
done
