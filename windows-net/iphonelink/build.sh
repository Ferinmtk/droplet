#!/bin/sh
# Builds the iPhone link's transport, a helper process, into out/: droplet-iphone.exe for
# Windows, and droplet-iphone for this machine (the Core tests run it on Linux). Needs Go
# (go.mod's version); no C compiler. The Android app's transport (android/iphonelink) is
# the code; this is a small main around it.
set -eu
cd "$(dirname "$0")"
mkdir -p out
rm -f out/*droplet_iphone* out/*.h
flags="-s -w -checklinkname=0"
# -checklinkname=0: pion/transport's interface lister (wlynxg/anet) reaches into net
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags="$flags" -o out/droplet-iphone.exe .
if [ "$(go env GOHOSTOS)" != windows ]; then
    CGO_ENABLED=0 go build -trimpath -ldflags="$flags" -o out/droplet-iphone .
fi
ls -l out
