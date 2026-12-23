#!/bin/bash
# Tests of app.sh with a pretend home folder and pretend pgrep, osascript and open.
set -euo pipefail
WORK="$(mktemp -d "${TMPDIR:-/tmp}/maki-app.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/repo/scripts" "$WORK/bin" "$WORK/home"; cp "$(dirname "$0")/app.sh" "$WORK/repo/scripts/"
export HOME="$WORK/home" PATH="$WORK/bin:$PATH" STATE="$WORK/state" MAKI_QUIT_SECONDS=1
printf '#!/bin/bash\n[[ -f "$STATE/running" ]]\n' >"$WORK/bin/pgrep"
printf '#!/bin/bash\necho quit >>"$STATE/log"; [[ -f "$STATE/refuses" ]] || rm -f "$STATE/running"\n' >"$WORK/bin/osascript"
printf '#!/bin/bash\necho "open $*" >>"$STATE/log"; touch "$STATE/running"\n' >"$WORK/bin/open"
chmod +x "$WORK/bin/"*
INSTALLED="$HOME/Applications/Maki Nightly.app"; BUILT="$WORK/repo/dist/nightly/Maki Nightly.app"; failed=0

start()  { rm -rf "$STATE" "$HOME/Applications" "$WORK/repo/dist"; mkdir -p "$STATE"; touch "$STATE/log"; }
app()    { mkdir -p "$1"; echo "$2" >"$1/version"; }
run()    { set +e; "$WORK/repo/scripts/app.sh" "$1" nightly >"$STATE/out" 2>&1; code=$?; set -e; }
check()  { [[ "$2" == "$3" ]] || { echo "FAIL  $1: expected “$2”, got “$3”"; failed=1; }; }
log()    { paste -sd, "$STATE/log"; }
version() { cat "$INSTALLED/version" 2>/dev/null || echo none; }

start; run open
check "nothing built" 1 "$code"

start; app "$BUILT" new; run open
check "open installs the build" "0 new open $INSTALLED" "$code $(version) $(log)"
check "only one copy stays" no "$([[ -d "$BUILT" ]] && echo yes || echo no)"

start; app "$INSTALLED" old; touch "$STATE/running"; app "$BUILT" new; run open
check "open leaves an open app alone" "0 old open -b dev.frami.maki.nightly" "$code $(version) $(log)"

start; app "$INSTALLED" old; touch "$STATE/running"; app "$BUILT" new; run restart
check "restart closes, replaces and opens" "0 new quit,open $INSTALLED" "$code $(version) $(log)"

start; app "$INSTALLED" old; app "$BUILT" new; run restart
check "restart of a closed app" "0 new open $INSTALLED" "$code $(version) $(log)"

start; app "$INSTALLED" old; touch "$STATE/running" "$STATE/refuses"; app "$BUILT" new; run restart
check "the user does not let it close" "1 old quit" "$code $(version) $(log)"
check "the build waits for the next time" new "$(cat "$BUILT/version")"

start; touch "$STATE/running"; run restart
check "restart without a build does not close" "1 " "$code $(log)"

[[ $failed -eq 0 ]] && echo "app.sh: all checks passed"; exit $failed
