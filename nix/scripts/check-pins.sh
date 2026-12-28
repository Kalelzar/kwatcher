#!/usr/bin/env bash
# Are the flake's inputs at the same commits as the submodules? Plain `zig build`
# reads the submodules and Nix the inputs, so a difference means that CI tests
# something else than what a checkout builds.
#
#   nix/scripts/check-pins.sh [commit]      (default HEAD; needs git, jq and,
#                                            for the two nested ones, the network)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
commit="${1:-HEAD}"
lock="$(git show "$commit:flake.lock")"
bad=0

input() { jq -r --arg n "$1" '.nodes[.nodes[.root].inputs[$n]].locked.rev' <<<"$lock"; }
compare() { # input, commit of the submodule, where
  if [ "$(input "$1")" = "$2" ]; then echo "ok       $1 $2"
  else echo "DIFFERS  $1: flake.lock $(input "$1"), $3 $2"; bad=1; fi
}
gitlink() { git ls-tree "$commit" "$1" | cut -d' ' -f3 | cut -f1; }
# A submodule's own submodule, read from the repo that has it.
nested() { # path of the outer one, path in it
  local url rev tmp
  url="$(git config --blob "$commit:.gitmodules" "submodule.$1.url")"; rev="$(gitlink "$1")"
  tmp="$(mktemp -d)"
  git init -q --bare "$tmp"
  git -C "$tmp" fetch -q --depth 1 --filter=blob:none "$url" "$rev"
  git -C "$tmp" ls-tree "$rev" "$2" | cut -d' ' -f3 | cut -f1
  rm -rf "$tmp"
}

compare zettel  "$(gitlink packages/zettel)" packages/zettel
compare zamqp   "$(gitlink packages/amqp/vendor/zamqp)" packages/amqp/vendor/zamqp
compare httpz   "$(gitlink packages/http/vendor/httpz)" packages/http/vendor/httpz
compare zstd    "$(gitlink packages/kwev/vendor/zstd)" packages/kwev/vendor/zstd
compare sqlite3 "$(gitlink packages/orm-sqlite/vendor/sqlite3)" packages/orm-sqlite/vendor/sqlite3
compare dataflow-lisp "$(nested packages/zettel vendor/dataflow-lisp)" "Zettel's vendor/dataflow-lisp"
compare rabbitmq-c    "$(nested packages/amqp/vendor/zamqp vendor/rabbitmq-c)" "zamqp's vendor/rabbitmq-c"
exit $bad
