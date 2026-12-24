#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
sources() { sha256sum go.mod main.go mounts.go mount_bind.go mount_client.go dns.go wifi.go dhcp.go cert.go guard.go remember.go attempt.go history.go setup.go descriptor.go content.go gamelist.go esthemes.go collections.go collections_io.go collections_paths.go listmeta.go listmove.go listwrite.go listpicture.go esxml.go mcpe.go catalog.go assets/attempt-causes.json | sha256sum | cut -d' ' -f1; }
if [ "${1:-}" = --check ]; then
 test -s prebuilt/andr36oid-direct
 test "$(sources)" = "$(cat prebuilt/source.sha256)"
 exit
fi
GO=${GO:-$(command -v go)}
"$GO" vet ./...
mkdir -p prebuilt
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOFLAGS='-trimpath -buildvcs=false' \
 "$GO" build -ldflags '-s -w -buildid=' -o prebuilt/andr36oid-direct.tmp .
mv prebuilt/andr36oid-direct.tmp prebuilt/andr36oid-direct
sources > prebuilt/source.sha256
