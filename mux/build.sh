#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --update-pins ) ]]; then
  echo "Usage: $0 [--update-pins]" >&2
  exit 2
fi

GO="${GO:-go}"
export GOENV=off GOWORK=off GOTOOLCHAIN=go1.27.5
export CGO_ENABLED=0 GOOS=windows GOFLAGS='' GOEXPERIMENT='' GOAMD64=v1 GOARM64=v8.0
mkdir -p ../dist
for arch in amd64 arm64; do
  GOARCH="$arch" "$GO" build -mod=readonly -buildvcs=false -trimpath -ldflags="-s -w" \
    -o "../dist/tsm-mux-windows-$arch.exe" .
done

python3 package.py "$@"
