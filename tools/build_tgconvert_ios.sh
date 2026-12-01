#!/bin/bash
set -e
cd "$(dirname "$0")"

FF="${FFMPEG_IOS:-$(cd .. && pwd)/deps/ffmpeg}"
ROOT="$(dirname "$FF")"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"

if [ ! -d "$FF/lib" ]; then
  echo "FFmpeg iOS static libs not found: $FF"
  echo "set FFMPEG_IOS to the directory containing include/ and lib/"
  exit 1
fi

EXTRA_INC=""
EXTRA_LIB="-L$FF/lib"
for name in bluray dav1d dvdnav dvdread openssl opus smb2 uavs3d webp xml2; do
  [ -d "$ROOT/$name/include" ] && EXTRA_INC="$EXTRA_INC -I$ROOT/$name/include"
  [ -d "$ROOT/$name/lib" ] && EXTRA_LIB="$EXTRA_LIB -L$ROOT/$name/lib"
done

xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=14.0 \
  -isysroot "$SDK" -fobjc-arc -O2 \
  -I "$FF/include" $EXTRA_INC \
  tgconvert_ios.m -o tgconvert_ios \
  $EXTRA_LIB \
  -lavformat -lavcodec -lswscale -lavutil -lswresample \
  -lsmb2 -luavs3d -ldav1d -lwebp -lwebpdemux -lsharpyuv -lopus -lbluray -ldvdread -ldvdnav \
  -lssl -lcrypto -lxml2 \
  -framework Foundation -framework CoreGraphics -framework ImageIO \
  -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework AudioToolbox \
  -framework Security \
  -lz -lbz2 -liconv -lc++

echo "built: $(pwd)/tgconvert_ios"
