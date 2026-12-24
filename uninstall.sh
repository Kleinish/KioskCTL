#!/bin/bash
# Release-directory entry point for uninstalling KioskCTL.
#
# This wrapper has no uninstall logic on purpose. It delegates to
# scripts/uninstall.sh, the only implementation. The release directory
# (docs/BUILDING.md) ships both files. The supporting-files tarball
# (release.yml packs examples, systemd, web and scripts) ships only
# scripts/uninstall.sh. With one implementation, both deliverables remove and
# preserve exactly the same things and cannot drift apart (#51).
#
# The path is resolved from this script's own location, so it works from any
# working directory.
set -euo pipefail
case "${BASH_SOURCE[0]}" in
  */*) dir=${BASH_SOURCE[0]%/*} ;;
  *) dir=. ;;
esac
exec bash "$dir/scripts/uninstall.sh" "$@"
