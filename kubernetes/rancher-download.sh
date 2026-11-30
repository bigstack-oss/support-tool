#!/usr/bin/env bash
# Legacy entry: output-directory [version]. No cluster or CLI availability required.
set -Eeuo pipefail
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
VERSION=${2:-${TARGET:-2.11.16}}
exec bash "$DIR/rancher-upgrade.sh" download "$VERSION" "${1:-.}/rancher-offline-v${VERSION#v}"
