#!/usr/bin/env bash
# AutoGraf uninstaller: removes only what AutoGraf installed; anything that was
# already on the system before (Grafana, packages, DB users, ...) is left alone.
#   sudo ./uninstall.sh [--keep-data] [-y]
set -e
for s in /opt/autograf/autograf.sh "$(dirname "$0")/autograf.sh"; do
  [[ -f $s ]] && exec bash "$s" --uninstall "$@"
done
echo "AutoGraf doesn't seem to be installed here." >&2
exit 1
