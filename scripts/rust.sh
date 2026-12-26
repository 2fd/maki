#!/bin/bash
# Builds the Rust library that reads the SQL of agents (Rust/maki-sql), and copies it to a file. The other scripts call it.
#
#   scripts/rust.sh [file]     default: .build/rust/libmaki_sql.a, where Package.swift looks for it. Run it before `swift build`
#   scripts/rust.sh --test     runs its tests
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v cargo >/dev/null || { echo "error: Rust is missing. Install it from https://rustup.rs and try again." >&2; exit 1; }
[[ "${1:-}" = /* || "${1:-}" = --test ]] || set -- "$ROOT/${1:-.build/rust/libmaki_sql.a}"
# The same one for every folder of the builds: only this script and Cargo.lock decide what is in it.
export CARGO_TARGET_DIR="${MAKI_RUST_TARGET:-$ROOT/.build/rust/target}" MACOSX_DEPLOYMENT_TARGET=26.0
cd "$ROOT/Rust/maki-sql"
# `--locked`: the exact crates of Cargo.lock, whose contents cargo checks.
if [[ "$1" = --test ]]; then exec cargo test --locked --release --quiet; fi
cargo build --locked --release --quiet --lib --target aarch64-apple-darwin
mkdir -p "$(dirname "$1")"; cp "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libmaki_sql.a" "$1"
