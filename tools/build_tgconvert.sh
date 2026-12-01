#!/bin/bash
set -e
cd "$(dirname "$0")"
clang -fobjc-arc -O2 -Wall \
  -framework Foundation -framework ImageIO -framework CoreGraphics \
  tgconvert.m -o tgconvert
echo "built: $(pwd)/tgconvert"
