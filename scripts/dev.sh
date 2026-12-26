#!/bin/bash
# Builds and tests with swiftc directly, for restrictive sandboxes where SwiftPM cannot run. `test-all` is also the way to run every
# suite outside of them: it gives each module a process of its own. `swift test` without a filter puts all of them in one, where the
# heavy suites delay the others until their time limits fail.
#
#   scripts/dev.sh build [Module...]     build modules (and their dependencies); default: all. The kind of each one is in modules.txt:
#                                        lib (Swift), exe, c (C, with a module map in Sources/<Module>/include), or rust (the same, for
#                                        the library of Rust/maki-sql)
#   scripts/dev.sh test <Module> [args]  build and run Tests/<Module>Tests (args go to swift-testing, e.g. --filter X)
#   scripts/dev.sh test-all [jobs]       build everything, then run every suite (default: 6 at a time)
#   scripts/dev.sh run <exe> [args]      build and run an executable
#   scripts/dev.sh check-package         verify Package.swift matches scripts/modules.txt
#   scripts/dev.sh test-signing          test how build-app.sh chooses its certificate
#   scripts/dev.sh embed-skill           write skills/makisql/SKILL.md into the sources, after a change in it
#
# DEV_OUT         output folder (default .build/dev). Use a different one per concurrent worker.
# DEV_CONFIG      debug (default) or release
# DEV_CHANNEL     prod (default) or nightly
# DEV_TEST_LIMIT  seconds that a test program can take before it is stopped (default 600, 0 for no limit)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${DEV_OUT:-.build/dev}"; CONFIG="${DEV_CONFIG:-debug}"; CHANNEL="${DEV_CHANNEL:-prod}"; OUT="$OUT/$CONFIG"
case "$CHANNEL" in prod) ;; nightly) OUT="$OUT-nightly" ;; *) echo "unknown channel: $CHANNEL" >&2; exit 2 ;; esac
[[ "$OUT" = /* ]] || OUT="$ROOT/$OUT"
mkdir -p "$OUT"
export DEV_TEST_LIMIT="${DEV_TEST_LIMIT:-600}"
# Swift Testing starts every test of a module at once. Hundreds of them share a few threads, so the time limits of each one also count the work of the others.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.ncpu)}"
DEVELOPER="$(xcode-select -p)"; PLATFORM="$DEVELOPER/Platforms/MacOSX.platform/Developer"
TESTING_PLUGINS="$DEVELOPER/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
# Not through xcrun, which complains in a sandbox where it cannot write its cache.
TOOLS="$DEVELOPER/Toolchains/XcodeDefault.xctoolchain/usr/bin"; [[ -x "$TOOLS/clang" ]] || TOOLS="$DEVELOPER/usr/bin"
FLAGS=(-sdk "$SDK" -target arm64-apple-macos26.0 -swift-version 6 -disable-sandbox -module-cache-path "$OUT/ModuleCache" -I "$OUT" -L "$OUT")
if [[ "$CONFIG" = release ]]; then FLAGS+=(-O -wmo); else FLAGS+=(-Onone -g -enable-testing -wmo -D DEBUG); fi

if [[ "$CHANNEL" = nightly ]]; then FLAGS+=(-D NIGHTLY); fi

row()  { grep -E "^$1\|" scripts/modules.txt || { echo "unknown module: $1" >&2; exit 2; }; }
kind() { row "$1" | cut -d'|' -f2; }
deps() { row "$1" | cut -d'|' -f3; }
# Transitive dependencies in topological order (modules.txt order), excluding the module itself.
closure() {
  local todo="$(deps "$1")" seen=" " d next
  while [[ -n "${todo// }" ]]; do
    next=""
    for d in $todo; do [[ "$seen" == *" $d "* ]] && continue; seen+="$d "; next+=" $(deps "$d")"; done
    todo="$next"
  done
  grep -vE '^#|^$' scripts/modules.txt | cut -d'|' -f1 | while read -r d; do [[ "$seen" == *" $d "* ]] && echo "$d"; done
  return 0
}
newer_than() { # stamp, paths... → true if anything is newer than the stamp
  local stamp="$1"; shift; [[ -e "$stamp" ]] || return 0
  [[ -n "$(find "$@" -newer "$stamp" 2>/dev/null | head -1)" ]]
}
links() { local d; for d in $(closure "$1"); do printf ' -l%s' "$d"; done; }
# Where the C modules that it uses, also through others, have their headers and module maps.
headers() { local d; for d in $(closure "$1"); do if [[ "$(kind "$d")" =~ ^(c|rust)$ ]]; then printf " -I %s" "Sources/$d/include"; fi; done; }

compile() {
  local m="$1" stamp="$OUT/$1.stamp" d inputs=("Sources/$1") sources=()
  for d in $(deps "$m"); do inputs+=("$OUT/$d.stamp"); done
  if [[ "$(kind "$m")" = rust ]]; then inputs+=(Rust/maki-sql scripts/rust.sh); fi
  newer_than "$stamp" "${inputs[@]}" scripts/modules.txt || return 0
  local extension=swift; [[ "$(kind "$m")" =~ ^(c|rust)$ ]] && extension=c
  while IFS= read -r f; do sources+=("$f"); done < <(find "Sources/$m" -name "*.$extension" | sort)
  [[ ${#sources[@]} -gt 0 ]] || { echo "no sources in Sources/$m" >&2; exit 1; }
  echo "• $m" >&2
  touch "$stamp.tmp"
  if [[ "$(kind "$m")" = rust ]]; then
    # In the folder of the caller, because a sandbox or another worker may have another one.
    MAKI_RUST_TARGET="${MAKI_RUST_TARGET:-$OUT/rust}" scripts/rust.sh "$OUT/lib$m.a"
  elif [[ "$(kind "$m")" = c ]]; then
    compile_c "$m" "${sources[@]}"
  elif [[ "$(kind "$m")" = lib ]]; then
    # shellcheck disable=SC2046
    swiftc "${FLAGS[@]}" $(headers "$m") -parse-as-library -module-name "$m" -emit-module -emit-module-path "$OUT/$m.swiftmodule" \
      -emit-library -static -o "$OUT/lib$m.a" "${sources[@]}"
  else
    local lib=(); [[ -e "Sources/$m/main.swift" ]] || lib=(-parse-as-library)
    # shellcheck disable=SC2046
    swiftc "${FLAGS[@]}" $(headers "$m") ${lib[@]+"${lib[@]}"} -module-name "$m" -o "$OUT/$m" "${sources[@]}" $(links "$m") -lsqlite3
  fi
  mv "$stamp.tmp" "$stamp"
}
# A module map in `include` is all that Swift needs to import it, here and in SwiftPM.
compile_c() {
  local m="$1" f objects=() flags=(-isysroot "$SDK" -target arm64-apple-macos26.0 -std=c17 -Wall -Wextra -Werror -fmodules -fmodules-cache-path="$OUT/ModuleCache" -I "Sources/$1/include"); shift
  if [[ "$CONFIG" = release ]]; then flags+=(-O2); else flags+=(-O0 -g); fi
  mkdir -p "$OUT/$m-objects"; rm -f "$OUT/$m-objects"/*.o "$OUT/lib$m.a"
  for f in "$@"; do
    objects+=("$OUT/$m-objects/$(basename "$f" .c).o")
    "$TOOLS/clang" "${flags[@]}" -c "$f" -o "${objects[${#objects[@]} - 1]}"
  done
  "$TOOLS/libtool" -static -o "$OUT/lib$m.a" "${objects[@]}"
}
build() { local m d; for m in "$@"; do for d in $(closure "$m"); do compile "$d"; done; compile "$m"; done; }

run_tests() {
  local m="$1"; shift; local dir="Tests/${m}Tests" sources=()
  build "$m"
  while IFS= read -r f; do sources+=("$f"); done < <(find "$dir" -name '*.swift' | sort)
  local gen="$OUT/$m-tests"; mkdir -p "$gen"
  cat >"$gen/main.swift" <<'SWIFT'
import Foundation
import Testing

// Nothing inside can stop a test that hangs, and “test-all” would wait for it for ever. macOS keeps a report with what each thread was doing.
if let limit = ProcessInfo.processInfo.environment["DEV_TEST_LIMIT"].flatMap(Double.init), limit > 0 {
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: limit)
        fputs("The tests did not end in \(Int(limit)) seconds, so they were stopped.\n", stderr)
        abort()
    }
}
// With a real screen, AppKit stops the run loop of the main thread when an event arrives. The one of an `await` here would return, and Swift
// would end the process with status 0 before its last test.
Task { await Testing.__swiftPMEntryPoint() as Never }
while true { CFRunLoopRun() }
SWIFT
  # shellcheck disable=SC2046
  swiftc "${FLAGS[@]}" $(headers "$m") -module-name "${m}Tests" -F "$PLATFORM/Library/Frameworks" -I "$PLATFORM/usr/lib" -L "$PLATFORM/usr/lib" \
    -plugin-path "$TESTING_PLUGINS" -Xlinker -rpath -Xlinker "$PLATFORM/Library/Frameworks" -Xlinker -rpath -Xlinker "$PLATFORM/usr/lib" \
    -o "$gen/run" "${sources[@]}" "$gen/main.swift" -l"$m" $(links "$m") -lsqlite3
  local shards=1
  # Their tests draw on the main thread, one after another, so only more processes make them faster. They are in suites inside of one suite.
  if [[ $# -eq 0 ]]; then case "$m" in DBWorkspaceUI) shards=5 ;; DBApprovalUI) shards=2 ;; esac; fi
  if [[ $shards -eq 1 ]]; then "$gen/run" "$@"; else run_shards "$gen" "$shards"; fi
}
# Runs the suites of a test program in several processes and adds up their results.
run_shards() {
  local gen="$1" shards="$2" i pids=() failed=0 tests=0 suites=0 count listed
  "$gen/run" --list-tests | sed -nE 's|^([^(`]*)/[^/]*$|\1|p' | sort | uniq -c | sort -rn | awk '{ print $2 }' >"$gen/suites"
  listed="$("$gen/run" --list-tests | grep -c '/')"
  for ((i = 0; i < shards; i++)); do
    "$gen/run" --filter "^($(awk -v n="$shards" -v i="$i" 'NR % n == i' "$gen/suites" | sed 's/\./\\./g' | paste -sd'|' -))/" >"$gen/shard-$i.log" 2>&1 & pids+=($!)
  done
  for ((i = 0; i < shards; i++)); do
    wait "${pids[$i]}" || failed=1
    cat "$gen/shard-$i.log"
    # Without the summary, the process ended before its last test.
    count="$(sed -nE 's/.*Test run with ([0-9]+) tests? in ([0-9]+) suites? .*/\1 \2/p' "$gen/shard-$i.log" | tail -1)"
    [[ -n "$count" ]] || { echo "shard $i has no summary"; failed=1; count="0 0"; }
    tests=$((tests + ${count% *})); suites=$((suites + ${count#* }))
  done
  # A suite that no process ran would be a silent hole.
  if [[ $tests -ne $listed ]]; then echo "$listed tests listed, $tests run"; failed=1; fi
  if [[ $failed -eq 0 ]]; then echo "Test run with $tests tests in $suites suites passed in $shards processes."; else echo "Test run with $tests tests in $suites suites failed in $shards processes."; return 1; fi
}

# The tests of a log that started and did not end, on one line.
unfinished() {
  awk '/ Test .* started\.$/ && !/ Test (run|case) / { sub(/^[^ ]+ Test /, ""); sub(/ started\.$/, ""); started[$0] = 1 }
    / Test .* (passed|failed) after / { sub(/^[^ ]+ Test /, ""); sub(/( with [0-9]+ test cases?)? (passed|failed) after .*/, ""); delete started[$0] }
    END { for (name in started) print name }' "$1" | sort | paste -sd' ' -
}

all() { grep -vE '^#|^$' scripts/modules.txt | cut -d'|' -f1; }
case "${1:-}" in
  build) shift; if [[ $# -eq 0 ]]; then set -- $(all); fi; build "$@" ;;
  test)  shift; run_tests "$@" ;;
  test-all)
    build $(all); mkdir -p "$OUT/logs"; failed=0
    # shellcheck disable=SC2016
    grep '|lib|' scripts/modules.txt | cut -d'|' -f1 | xargs -P "${2:-6}" -n 1 bash -c '
      log="$1/$2.log"; "$0" test "$2" >"$log" 2>&1; code=$?
      # AppKit can end a test process early with status 0, so the summary line is what counts.
      summary="$(grep -E "Test run with .* (passed|failed)" "$log" | tail -1)"
      if [[ $code -eq 0 && "$summary" == *passed* ]]; then echo "ok    $2: ${summary#*with }"
      elif [[ -n "$summary" ]]; then echo "FAIL  $2: $summary ($log)"; exit 1
      else echo "FAIL  $2: no summary, exit $code. It was running: $("$0" unfinished "$log") ($log)"; exit 1; fi
    ' "$ROOT/scripts/dev.sh" "$OUT/logs" || failed=1
    if MAKI_RUST_TARGET="${MAKI_RUST_TARGET:-$OUT/rust}" scripts/rust.sh --test >"$OUT/logs/rust.log" 2>&1; then echo "ok    Rust/maki-sql"; else echo "FAIL  Rust/maki-sql ($OUT/logs/rust.log)"; failed=1; fi
    for script in signing app; do
      if "scripts/$script-tests.sh" >"$OUT/logs/$script.log" 2>&1; then echo "ok    $script.sh"; else echo "FAIL  $script.sh ($OUT/logs/$script.log)"; failed=1; fi
    done
    # The app has the files, and the pictures of the tests draw the icon again: only here can an old file be seen.
    for channel in prod nightly; do
      "$OUT/uisnap" --icon "$channel" "$OUT/logs/$channel.icns" 2>/dev/null
      if cmp -s "$OUT/logs/$channel.icns" "Resources/AppIcon-$channel.icns"; then echo "ok    icon $channel"
      else echo "FAIL  icon $channel is old. Run: scripts/dev.sh run uisnap --icon $channel Resources/AppIcon-$channel.icns"; failed=1; fi
    done
    exit $failed ;;
  unfinished) unfinished "$2" ;;
  test-signing) exec scripts/signing-tests.sh ;;
  embed-skill)
    # As a source and not as a resource: a bundle of resources would have to be found, copied and signed with each executable.
    { printf '// Written by “scripts/dev.sh embed-skill” from skills/makisql/SKILL.md. Change that file, not this one.\nextension AgentSkill {\n    static let source = ##"""\n'
      cat skills/makisql/SKILL.md; printf '\n"""##\n}\n'; } >Sources/DBAgent/CLI/Skill/AgentSkillSource.swift ;;
  run)   shift; exe="$1"; shift; build "$exe"; exec "$OUT/$exe" "$@" ;;
  check-package)
    expected="$(grep -vE '^#|^$' scripts/modules.txt | while IFS='|' read -r n _ d; do echo "$n:$(tr ' ' '\n' <<<"$d" | sort | xargs)"; done | sort)"
    actual="$(CLANG_MODULE_CACHE_PATH="$OUT/ModuleCache" swift package --disable-sandbox dump-package 2>/dev/null | jq -r '.targets[] | select(.type != "test") | "\(.name):\([.dependencies[].byName[0]] | sort | join(" "))"' | LC_ALL=C sort)"
    LC_ALL=C sort <<<"$expected" >"$OUT/expected.txt"; echo "$actual" >"$OUT/actual.txt"
    diff "$OUT/expected.txt" "$OUT/actual.txt" && echo "Package.swift matches modules.txt" ;;
  *) sed -n '2,19p' "$0"; exit 2 ;;
esac
