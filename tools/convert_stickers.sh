#!/bin/bash
#
# Batch-convert Telegram sticker files.
#   ./convert_stickers.sh <file-or-dir> [output-dir] [--thumb]
#
# .webp/.gif/.png/.jpg  -> tgconvert (ImageIO)
# .tgs                  -> tgs2gif.js (lottie-web + Chrome)
# .webm                 -> tgconvert (needs ffmpeg in PATH)
#
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-}"
OUT="${2:-}"
THUMB=0
for arg in "$@"; do [ "$arg" = "--thumb" ] && THUMB=1; done

if [ -z "$SRC" ] || [ ! -e "$SRC" ]; then
  echo "usage: $0 <file-or-dir> [output-dir] [--thumb]"
  exit 2
fi
if [ -z "$OUT" ] || [ "$OUT" = "--thumb" ]; then
  if [ -d "$SRC" ]; then OUT="$SRC/converted"; else OUT="$(dirname "$SRC")/converted"; fi
fi
mkdir -p "$OUT"

convert_one() {
  local file="$1"
  local base
  base="$(basename "${file%.*}")"
  local ext="${file##*.}"
  ext="$(echo "$ext" | tr '[:upper:]' '[:lower:]')"

  case "$ext" in
    tgs)
      if [ "$THUMB" = "1" ]; then
        echo "skip tgs thumbnail: $file"
        return
      fi
      if ! command -v node >/dev/null 2>&1; then
        echo "skip tgs (node missing): $file"
        return
      fi
      node "$HERE/tgs2gif.js" "$file" "$OUT/$base.gif" --width 512 \
        && echo "ok  $file -> $OUT/$base.gif"
      ;;
    webm|mp4|mov)
      if [ "$THUMB" = "1" ]; then
        # first frame -> jpg via ffmpeg
        if command -v ffmpeg >/dev/null 2>&1; then
          ffmpeg -y -hide_banner -loglevel error -i "$file" -frames:v 1 "$OUT/$base.jpg" \
            && echo "ok  $file -> $OUT/$base.jpg"
        else
          echo "skip webm thumbnail (ffmpeg missing): $file"
        fi
      else
        "$HERE/tgconvert" "$file" -o "$OUT/$base.gif" -f gif \
          && echo "ok  $file -> $OUT/$base.gif"
      fi
      ;;
    webp|gif|png|jpg|jpeg)
      if [ "$THUMB" = "1" ]; then
        "$HERE/tgconvert" "$file" --thumb -o "$OUT/$base.jpg" \
          && echo "ok  $file -> $OUT/$base.jpg"
      else
        "$HERE/tgconvert" "$file" -o "$OUT/$base.gif" -f gif \
          && echo "ok  $file -> $OUT/$base.gif"
      fi
      ;;
    *)
      echo "skip $file"
      ;;
  esac
}

if [ -d "$SRC" ]; then
  find "$SRC" -type f \( -iname '*.webp' -o -iname '*.gif' -o -iname '*.png' \
       -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.tgs' -o -iname '*.webm' \) \
    -print0 | while IFS= read -r -d '' file; do convert_one "$file"; done
else
  convert_one "$SRC"
fi
echo "output: $OUT"
