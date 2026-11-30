#!/usr/bin/env bash
# Legacy entry: package-directory [version]. Missing package falls back online.
set -Eeuo pipefail
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PACKAGE=${1:-${BUNDLE:-}}
VERSION=${2:-${TARGET:-}}
if [[ -z "$VERSION" && -f "$PACKAGE/manifest.tsv" ]]; then
  VERSION=$(awk -F '\t' '$1=="version" {print $2; exit}' "$PACKAGE/manifest.tsv")
fi
if [[ -z "$VERSION" && -d "$PACKAGE" ]]; then
  shopt -s nullglob
  charts=("$PACKAGE"/rancher-*.tgz)
  if (( ${#charts[@]} == 1 )); then VERSION=${charts[0]##*/rancher-}; VERSION=${VERSION%.tgz}; fi
fi
VERSION=${VERSION:-2.11.16}
PACKAGE=${PACKAGE:-$PWD/rancher-offline-v${VERSION#v}}
exec bash "$DIR/rancher-upgrade.sh" offline "$VERSION" "$PACKAGE"
