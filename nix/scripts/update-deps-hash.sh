#!/usr/bin/env bash
# TOFU helper for the zig-fetch fixed-output derivation: build <ref>#zigDeps
# and, when the hash mismatches (fresh stub or changed external deps), write
# the real hash into the flake.nix inside it.
#
#   update-deps-hash.sh [flake-ref] [extra nix build args...]
#
# flake-ref defaults to "." — a plain directory is passed to nix verbatim
# (auto-detected as a git flake when inside a repo, so flake.nix must be at
# least staged), and a "path:/..." ref is used as-is for scratch fleets.
# Exits 0 when the hash is already correct.
set -uo pipefail

ref="${1:-.}"
if [ $# -gt 0 ]; then shift; fi

dir="${ref#path:}"
flake="$dir/flake.nix"
if [ ! -f "$flake" ]; then
  echo "no flake.nix in $dir" >&2
  exit 1
fi
if ! grep -q 'depsHash = "sha256-' "$flake"; then
  echo "no depsHash in $flake; nothing to do"
  exit 0
fi

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

if nix build "$ref#zigDeps" --no-link --no-write-lock-file "$@" 2>"$log"; then
  echo "zigDeps builds; depsHash already correct."
  exit 0
fi

got="$(sed -n 's/.*got: *\(sha256-[A-Za-z0-9+/=]*\).*/\1/p' "$log" | head -1)"
if [ -z "$got" ]; then
  echo "zigDeps build failed for a reason other than a hash mismatch:" >&2
  cat "$log" >&2
  exit 1
fi

sed -i "s|depsHash = \"sha256-[^\"]*\"|depsHash = \"$got\"|" "$flake"
echo "depsHash in $flake updated to $got"
