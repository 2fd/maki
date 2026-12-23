# Chooses the certificate for build-app.sh, which sources this file.
#
# The Keychain knows the app by its bundle id and its team, so a build of another team is another app for it, and macOS asks for the
# password again (BLD-3). That is why the team never changes by itself.

# The team that signed an app. Nothing if it is not there, has no team, or is another app with the same name.
team_of_app() { # path, bundle id
  local info; info="$(codesign -dvv "$1" 2>&1 || true)"
  if grep -qxF "Identifier=$2" <<<"$info"; then sed -nE "s/^TeamIdentifier=([A-Z0-9]{10})$/\1/p" <<<"$info"; fi
}

# The valid certificates of Apple, one per line: hash, team and name, separated by tabs. The code that Apple Development certificates
# have in their name is not the team.
certificates() {
  local pems line hash name team pattern='^ *[0-9]+\) ([0-9A-F]{40}) "((Developer ID Application|Apple Development): .*)"'
  pems="$(security find-certificate -a -Z -p)"
  while IFS= read -r line; do
    [[ "$line" =~ $pattern ]] || continue
    hash="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[2]}"
    team="$(awk -v hash="$hash" '/^SHA-1 hash:/ { isIt = ($3 == hash) } /BEGIN CERTIFICATE/ && isIt { on = 1 } on { print } /END CERTIFICATE/ && on { exit }' <<<"$pems" \
      | /usr/bin/openssl x509 -noout -subject -nameopt multiline 2>/dev/null | sed -nE 's/^ *organizationalUnitName *= *//p' || true)"
    printf '%s\t%s\t%s\n' "$hash" "${team:-unknown}" "$name"
  done < <(security find-identity -v -p codesigning)
}

# Prints the hash of the certificate to sign with: of the team that signed the app before, if there is one, and Developer ID first.
choose_certificate() { # team of the app that is already there, or nothing
  local previous="$1" found type chosen
  found="$(certificates)"
  [[ -n "$found" ]] || fail "no Apple signing certificate found. Create a free one in Xcode > Settings > Accounts >
Manage Certificates > + > Apple Development, or pass --adhoc (macOS will ask for your password after every rebuild)."
  if [[ -n "$previous" ]]; then
    chosen="$(awk -F'\t' -v team="$previous" '$2 == team' <<<"$found")"
    [[ -n "$chosen" ]] || fail "the app that you have was signed by team $previous, and there is no valid certificate of that team.
macOS would ask for your password again. To change the team, set CODESIGN_IDENTITY to one of these:
$(sed 's/^/  /' <<<"$found")"
    found="$chosen"
  elif [[ "$(cut -f2 <<<"$found" | sort -u | wc -l)" -gt 1 ]]; then
    fail "there are certificates of more than one team. Set CODESIGN_IDENTITY to the one of the app:
$(sed 's/^/  /' <<<"$found")"
  fi
  for type in "Developer ID Application" "Apple Development"; do
    chosen="$(awk -F'\t' -v type="$type:" 'index($3, type) == 1 { print $1; exit }' <<<"$found")"
    if [[ -n "$chosen" ]]; then echo "$chosen"; return; fi
  done
}
