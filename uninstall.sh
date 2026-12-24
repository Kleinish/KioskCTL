#!/bin/bash
# Release-directory entry point. The uninstaller is scripts/uninstall.sh, which
# also ships in the release supporting-files tarball.
set -euo pipefail
case "${BASH_SOURCE[0]}" in
  */*) dir=${BASH_SOURCE[0]%/*} ;;
  *) dir=. ;;
esac
exec bash "$dir/scripts/uninstall.sh" "$@"
