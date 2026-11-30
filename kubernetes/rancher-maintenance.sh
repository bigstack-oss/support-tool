#!/usr/bin/env bash
# Compatibility entry point; rancher-upgrade.sh is the standalone implementation.
set -Eeuo pipefail
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$DIR/rancher-upgrade.sh" "$@"
