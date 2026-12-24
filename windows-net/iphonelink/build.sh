#!/bin/sh
# Builds the iPhone link's transport into out/: droplet_iphone.dll on Windows (with
# MinGW's gcc, as GitHub's Windows runners have it), libdroplet_iphone.so elsewhere
# (the Core tests load it on Linux). Needs Go (go.mod's version) and a C compiler.
# The Android app's transport (android/iphonelink) is the code; this wraps it in a C API.
set -eu
cd "$(dirname "$0")"
mkdir -p out
case "$(go env GOOS)" in
    windows) name=droplet_iphone.dll ;;
    darwin) name=libdroplet_iphone.dylib ;;
    *) name=libdroplet_iphone.so ;;
esac
# -checklinkname=0: pion/transport's interface lister (wlynxg/anet) reaches into net
CGO_ENABLED=1 go build -buildmode=c-shared -trimpath -ldflags="-s -w -checklinkname=0" -o "out/$name" .
rm -f out/*.h
echo "built out/$name"
