#!/bin/bash
# Tests of the choice of certificate in signing.sh, with stand-ins for `security` and `codesign` and certificates made on the spot.
# Run them with `scripts/dev.sh test-signing`.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/signing.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
fail() { echo "error: $*" >&2; exit 1; }
. scripts/signing.sh

# Both read what the test wrote: a list of certificates, and one signature for each app.
security() { case "$1" in find-certificate) cat "$WORK/pems" ;; find-identity) cat "$WORK/identities" ;; *) return 1 ;; esac; }
codesign() { cat "$WORK/$(basename "${!#}").signature" 2>/dev/null || return 1; }

reset() { : >"$WORK/pems"; : >"$WORK/identities"; }
certificate() { # variable for its hash, type, name with the code of the person, team
  local pem="$WORK/$1.pem" hash
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/key" -out "$pem" -days 2 -subj "/CN=$2: $3/OU=$4/O=Test/C=US" 2>/dev/null
  hash="$(/usr/bin/openssl x509 -noout -fingerprint -sha1 -in "$pem" | sed 's/.*=//; s/://g')"
  { echo "SHA-256 hash: 00"; echo "SHA-1 hash: $hash"; cat "$pem"; } >>"$WORK/pems"
  echo "  $(($(wc -l <"$WORK/identities") + 1))) $hash \"$2: $3\"" >>"$WORK/identities"
  printf -v "$1" '%s' "$hash"
}
failures=0
check() { # what, expected, actual
  if [[ "$3" == $2 ]]; then echo "ok    $1"; else echo "FAIL  $1: expected “$2”, got “$3”"; failures=1; fi
}
choice() { (choose_certificate "$1" "${2:-prod}") 2>&1 || true; } # team, channel

reset
check "without certificates it says how to get one" "error: no Apple signing certificate found*" "$(choice "")"

certificate personal "Apple Development" "Ada (PERSON0001)" PERSONAL01
check "the only one there is" "$personal" "$(choice "")"
certificate release "Developer ID Application" "Ada (PERSONAL01)" PERSONAL01
check "Developer ID goes first in a team" "$release" "$(choice "")"
check "but not for nightly" "$personal" "$(choice "" nightly)"
check "the team of the app that is there" "$release" "$(choice PERSONAL01)"

certificate employer "Developer ID Application" "Employer Inc (EMPLOYER01)" EMPLOYER01
check "two teams and no app stop the build" "error: there are certificates of more than one team.*$personal*PERSONAL01*$employer*EMPLOYER01*" "$(choice "")"
check "with an app its team wins, whatever the order" "$release" "$(choice PERSONAL01)"
check "also when it only has Apple Development" "$employer" "$(choice EMPLOYER01)"
check "nightly takes Developer ID if the team has nothing else" "$employer" "$(choice EMPLOYER01 nightly)"
check "another team never takes the place of the first" "error: there is no valid certificate of team GONE000001*CODESIGN_TEAM*" "$(choice GONE000001)"

reset
certificate first "Apple Development" "Ada (PERSON0001)" PERSONAL01
certificate second "Apple Development" "Ada (PERSON0002)" COMPANY001
check "the name of Apple Development does not tell the team" "error: there are certificates of more than one team.*" "$(choice "")"
check "but its contents do" "$second" "$(choice COMPANY001)"

printf 'Identifier=dev.frami.maki\nTeamIdentifier=PERSONAL01\n' >"$WORK/Signed.app.signature"
printf 'Identifier=dev.frami.maki\nTeamIdentifier=not set\n' >"$WORK/Adhoc.app.signature"
check "reads the team of an app" "PERSONAL01" "$(team_of_app Signed.app dev.frami.maki)"
check "ignores another app with the same name" "" "$(team_of_app Signed.app dev.frami.maki.nightly)"
check "an ad-hoc signature has no team" "" "$(team_of_app Adhoc.app dev.frami.maki)"
check "there may be no app" "" "$(team_of_app Missing.app dev.frami.maki)"

# The whole script, up to the build: BUILDER has a value that it does not know, so getting there ends with the usage and status 2.
export -f security codesign; export WORK
status() { local code=0; env "$@" BUILDER=none scripts/build-app.sh prod >"$WORK/output" 2>&1 || code=$?; echo "$code"; }
check "build-app.sh stops before building" "1" "$(status CODESIGN_IDENTITY=)"
check "build-app.sh takes the one it is told" "2" "$(status CODESIGN_IDENTITY="$second")"
check "build-app.sh takes the team it is told" "2" "$(status CODESIGN_IDENTITY= CODESIGN_TEAM=COMPANY001)"
check "build-app.sh does not sign with another team" "1" "$(status CODESIGN_IDENTITY= CODESIGN_TEAM=GONE000001)"
exit $failures
