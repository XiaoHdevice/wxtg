#!/bin/sh
# wxtg 一键编译
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-$HOME/theos}"
make package
ls -l packages/*.deb
