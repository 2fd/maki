#!/bin/bash
# Opens and closes the app that scripts/build-app.sh builds.
#
#   scripts/app.sh open <prod|nightly>      open the last build, or bring the app to the front if it is open
#   scripts/app.sh quit <prod|nightly>      close it as ⌘Q does
#   scripts/app.sh restart <prod|nightly>   close it and open the last build
#
# The app runs from ~/Applications and not from dist, so that a build never changes the files of an app that is open.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { sed -n '2,8p' "$0"; exit 2; }
fail()  { echo "error: $*" >&2; exit 1; }

[[ $# -eq 2 ]] || usage
case "$2" in
  prod)    NAME="Maki";         BUNDLE_ID="dev.frami.maki" ;;
  nightly) NAME="Maki Nightly"; BUNDLE_ID="dev.frami.maki.nightly" ;;
  *) usage ;;
esac
BUILT="dist/$2/$NAME.app"
INSTALLED="$HOME/Applications/$NAME.app"
# How long the user has to answer if there are unsaved changes.
PATIENCE="${MAKI_QUIT_SECONDS:-120}"

# Wherever it was opened from.
is_running() { pgrep -f "/$NAME\.app/Contents/MacOS/Maki" >/dev/null; }

# As ⌘Q: the app asks about unsaved changes, stops what runs in the servers and closes its tunnels. It is never killed, because it can be
# in the middle of a restore.
quit() {
  is_running || return 0
  echo "Closing $NAME"
  osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$BUNDLE_ID').js.forEach(app => app.terminate)" >/dev/null
  local end=$((SECONDS + PATIENCE))
  while is_running; do
    [[ $SECONDS -lt $end ]] || fail "$NAME is still open, so nothing was replaced. It may be waiting for your answer."
    sleep 0.2
  done
}

# Moved and not copied: with two copies, macOS could open the other one when makisql asks for the app.
install() {
  [[ -d "$BUILT" ]] || return 0
  mkdir -p "$HOME/Applications"
  rm -rf "$INSTALLED"
  mv "$BUILT" "$INSTALLED"
}

launch() {
  [[ -d "$INSTALLED" ]] || fail "$NAME is not built yet. Run: make build"
  echo "Opening $INSTALLED"
  open "$INSTALLED"
}

case "$1" in
  open)
    if is_running; then
      [[ ! -d "$BUILT" ]] || echo "$NAME is already open. To use the last build, run: make restart"
      open -b "$BUNDLE_ID"
    else install; launch; fi ;;
  quit) quit ;;
  restart) [[ -d "$BUILT" || -d "$INSTALLED" ]] || fail "$NAME is not built yet. Run: make build"; quit; install; launch ;;
  *) usage ;;
esac
