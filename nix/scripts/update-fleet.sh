#!/usr/bin/env bash
# Fleet updater: bump every git submodule pin in dependency order and refresh
# the nix flake locks. The dependency graph is derived purely from the
# submodule tree — each top-level submodule's own .gitmodules names its deps,
# and an edge is kept when the dep's URL is itself a top-level submodule (this
# drops non-fleet vendors like zamqp/zstd/sqlite3) — so the script works for
# any kw workspace: the kwatcher umbrella (packages/*), kwatcher-secret
# (vendor/*), and future standalone apps.
#
# For each top-level submodule in topological order: rebase onto its remote
# tip, bump its own vendored pins to the just-pushed revs of its deps, relock
# its flake, TOFU the deps hash, build, commit, push. Then the workspace root:
# bump the top-level pins, relock, push to the root's OWN branch. Deps must be
# fully pushed before a dependent relocks (flake inputs resolve via the
# forge), which is why the pin bump and the relock interleave in one pass.
#
# NOTE: this script COMMITS AND PUSHES in every submodule repo and the root —
# run deliberately. Local commits sitting in submodules are rebased onto the
# remote tip and PUBLISHED. Only submodule pins and flake files are ever
# committed; other uncommitted work is left alone (a warning is printed).
#
# Idempotent: a rerun after a mid-fleet failure fast-forwards finished repos,
# skips already-correct pins, and no-ops empty commits and pushes.
#
#   update-fleet.sh [--dry-run] [--no-build] [--no-push] [--init] [--print-order] <workspace-root>
#
#   --dry-run      fetch + report only: branches, ahead/behind counts, the
#                  topological order, and pending pin bumps (predicted against
#                  the fetched remote tips). No rebase, commit, nix, or push.
#   --no-build     skip `nix build .#default` per repo; locks and depsHash
#                  still update, breakage surfaces on the next full run.
#   --no-push      sync + pin bump + commit only. Skips the nix steps too:
#                  flake inputs resolve via the forge, so relocking against
#                  unpushed deps would pin stale revs by construction.
#   --init         initialize uninitialized top-level submodules instead of
#                  refusing.
#   --print-order  print the derived topological order and exit.
#
#   KW_NIX  kw-nix checkout (for update-deps-hash.sh), default ~/Code/nix/kw-nix
set -euo pipefail

DRY_RUN=false NO_BUILD=false NO_PUSH=false DO_INIT=false PRINT_ORDER=false
ROOT=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --no-build) NO_BUILD=true ;;
    --no-push) NO_PUSH=true ;;
    --init) DO_INIT=true ;;
    --print-order) PRINT_ORDER=true ;;
    -*) echo "unknown flag: $arg" >&2; exit 2 ;;
    *) ROOT="$arg" ;;
  esac
done
[ -n "$ROOT" ] || { echo "usage: update-fleet.sh [flags] <workspace-root>" >&2; exit 2; }
ROOT="$(cd "$ROOT" && pwd)"
KW_NIX="${KW_NIX:-$HOME/Code/nix/kw-nix}"

die() { echo "!! $*" >&2; exit 1; }

# $HOME is itself a git repo: never run git in a directory that doesn't have
# its own .git, or the commands land in the wrong repository.
guard() {
  [ "$(git rev-parse --show-toplevel)" = "$PWD" ] \
    || die "$PWD is not its own git toplevel; refusing"
}

refuse_mid_rebase() { # cwd = repo
  if [ -d "$(git rev-parse --git-path rebase-merge)" ] \
  || [ -d "$(git rev-parse --git-path rebase-apply)" ]; then
    die "$PWD has a rebase in progress; finish or abort it first"
  fi
}

warn_dirt() { # cwd = repo; flake files and submodule pin drift are expected
  local subs="" dirt="" line path
  if [ -f .gitmodules ]; then
    subs="$(git config -f .gitmodules --get-regexp '^submodule\..*\.path$' | awk '{print $2}')"
  fi
  while IFS= read -r line; do
    path="${line:3}"
    case "$path" in flake.nix|flake.lock|.gitattributes) continue ;; esac
    if [ -n "$subs" ] && grep -qxF "$path" <<<"$subs"; then continue; fi
    dirt+="$line"$'\n'
  done < <(git status --porcelain)
  if [ -n "$dirt" ]; then
    echo "  !! uncommitted non-flake changes here (NOT included in the push):"
    printf '%s' "$dirt" | sed 's/^/     /'
  fi
}

commit_if_staged() {
  git diff --cached --quiet || git commit -m "$1"
}

repo_branch() { # $1 = repo dir; checked-out branch, else remote default, else master
  local h
  git -C "$1" symbolic-ref --short -q HEAD && return 0
  h="$(git -C "$1" symbolic-ref --short -q refs/remotes/origin/HEAD || true)"
  if [ -n "$h" ]; then printf '%s\n' "${h#origin/}"; else echo master; fi
}

reattach_head() { # cwd = repo, $1 = branch; move a detached HEAD back onto $1
  local branch="$1"
  git symbolic-ref -q HEAD >/dev/null && return 0
  if ! git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
    git checkout -q -b "$branch"
  elif git merge-base --is-ancestor "refs/heads/$branch" HEAD; then
    git checkout -q -B "$branch" HEAD # the branch keeps any detached-ahead commits
  elif git merge-base --is-ancestor HEAD "refs/heads/$branch"; then
    git checkout -q "$branch" # detached at an old pin; the branch is already past it
  else
    die "$PWD: detached HEAD and $branch have diverged; reconcile manually"
  fi
  echo "    reattached HEAD to $branch"
}

checkout_pin() { # $1 = repo dir, $2 = sha; check out sha without detaching when sane
  local dir="$1" sha="$2" branch ref attach=true
  branch="$(repo_branch "$dir")"
  # The fleet only ever pins branch tips, so normally the branch and its
  # remote-tracking ref (which may lag a just-pushed rev) are ancestors of the
  # target and the branch can simply move there. A pin off the branch line
  # gets an honest detached checkout instead.
  for ref in "refs/heads/$branch" "refs/remotes/origin/$branch"; do
    if git -C "$dir" rev-parse -q --verify "$ref" >/dev/null \
       && ! git -C "$dir" merge-base --is-ancestor "$ref" "$sha"; then
      attach=false
    fi
  done
  if $attach; then
    git -C "$dir" checkout -q -B "$branch" "$sha"
  else
    git -C "$dir" checkout -q "$sha"
  fi
}

# Submodule discovery: everything is keyed by normalized URL because path and
# repo name diverge (packages/template -> kw-placeholder, packages/zettel ->
# zettel), while nested vendor/<dir> names match the top-level <dir> only by
# convention.
declare -A URL2PATH=() PATH2URL=() FINAL=()

norm_url() { local u="${1%/}"; u="${u%.git}"; printf '%s' "${u,,}"; }

load_managed() { # $1 = workspace root
  local key path name url
  URL2PATH=() PATH2URL=()
  while read -r key path; do
    name="${key#submodule.}"; name="${name%.path}"
    url="$(git config -f "$1/.gitmodules" "submodule.$name.url")"
    URL2PATH["$(norm_url "$url")"]="$path"
    PATH2URL["$path"]="$(norm_url "$url")"
  done < <(git config -f "$1/.gitmodules" --get-regexp '^submodule\..*\.path$')
}

topo_paths() { # $1 = workspace root; emits top-level paths, deps first
  {
    local p gm key url dep
    # self-pairs register nodes with no managed edges
    for p in "${!PATH2URL[@]}"; do printf '%s %s\n' "$p" "$p"; done
    for p in "${!PATH2URL[@]}"; do
      gm="$1/$p/.gitmodules"
      [ -f "$gm" ] || continue
      while read -r key url; do
        dep="${URL2PATH[$(norm_url "$url")]:-}"
        if [ -n "$dep" ] && [ "$dep" != "$p" ]; then printf '%s %s\n' "$dep" "$p"; fi
      done < <(git config -f "$gm" --get-regexp '^submodule\..*\.url$')
    done
  } | tsort # a cycle makes tsort fail, which aborts the run via pipefail
}

bump_pin() { # $1 = repo dir, $2 = submodule path within it, $3 = target sha
  local dir="$1" path="$2" sha="$3" cur
  cur="$(git -C "$dir" rev-parse -q --verify ":$path" || true)"
  if [ "$cur" = "$sha" ]; then return 0; fi
  echo "    pin $path: ${cur:0:10} -> ${sha:0:10}"
  if $DRY_RUN; then return 0; fi
  if [ -e "$dir/$path/.git" ]; then
    # initialized checkout: move the worktree, then record the gitlink —
    # via checkout_pin, which keeps HEAD attached to the branch whenever the
    # target sits on it instead of detaching.
    if [ "$(git -C "$dir/$path" rev-parse HEAD)" != "$sha" ]; then
      git -C "$dir/$path" cat-file -e "$sha^{commit}" 2>/dev/null \
        || git -C "$dir/$path" fetch -q origin "$sha" \
        || git -C "$dir/$path" fetch -q origin
      checkout_pin "$dir/$path" "$sha"
    elif ! git -C "$dir/$path" symbolic-ref -q HEAD >/dev/null; then
      # already at the target but detached (e.g. a past `submodule update`):
      # reattach when the branch agrees
      checkout_pin "$dir/$path" "$sha"
    fi
    git -C "$dir" add -- "$path"
  else
    # gitlink only: index surgery, no checkout needed
    git -C "$dir" update-index --add --cacheinfo "160000,$sha,$path"
  fi
}

# Commits whatever is staged — the pin bump from the caller included — as
# ONE commit, so a run adds a single commit per repo instead of a pin-bump
# commit followed by a lock commit.
nix_steps() { # cwd = repo
  local msg="nix: bump flake locks [skip ci]"
  git diff --cached --quiet || msg="chore: Bump dependencies [skip ci]"
  if [ ! -f flake.nix ]; then
    echo "    (no flake.nix; skipping nix steps)"
    commit_if_staged "$msg"
    return 0
  fi
  local buildflags=(--no-link --print-build-logs)
  git add flake.nix # a plain `.` flake ref only sees staged content
  # gen-flakes.sh also drops a .gitattributes (vendor/packages export-ignore)
  # next to every stub; it must land in the same commit as the
  # ?exportIgnore=1 URLs or consumers keep seeing the gitlink narHashes.
  [ ! -f .gitattributes ] || git add .gitattributes
  if [ -f flake.lock ]; then
    # `update --refresh`, not `lock`: lock only ADDS missing inputs, and
    # without --refresh nix's ~1h git-ref cache can resolve a dep we pushed
    # seconds ago to its stale pre-push rev.
    nix flake update --refresh
    git add flake.lock
  else
    # lockless repos (kwatcher-secret floats its inputs) stay lockless
    buildflags+=(--no-write-lock-file)
  fi
  # --force: the pin bump above may have changed external zon deps, and an
  # unchanged depsHash would otherwise silently reuse the stale fetch output.
  "$KW_NIX/scripts/update-deps-hash.sh" --force .
  if ! $NO_BUILD; then
    nix build .#default "${buildflags[@]}"
  fi
  git add flake.nix
  [ ! -f .gitattributes ] || git add .gitattributes
  [ ! -f flake.lock ] || git add flake.lock
  commit_if_staged "$msg"
}

sync_repo() { # cwd = repo
  local branch behind ahead
  branch="$(repo_branch .)"
  git fetch origin
  if git rev-parse --verify -q "origin/$branch" >/dev/null; then
    if $DRY_RUN; then
      read -r behind ahead < <(git rev-list --left-right --count "origin/$branch...HEAD")
      echo "    origin/$branch: behind $behind, ahead $ahead"
      if [ "$ahead" -gt 0 ]; then
        echo "    note: $ahead local commit(s) would be rebased and PUBLISHED"
      fi
      if ! git symbolic-ref -q HEAD >/dev/null; then
        echo "    note: detached HEAD (a real run reattaches it to $branch)"
      fi
    else
      # a detached HEAD (submodule-update fallout) is reattached first, so the
      # rebase — and everything committed later in the run — lands on the
      # branch instead of perpetuating the detachment
      reattach_head "$branch"
      git rebase --autostash "origin/$branch"
    fi
  else
    echo "    (no origin/$branch; leaving as-is)"
  fi
}

do_package() { # $1 = top-level submodule path
  local path="$1" dir="$ROOT/$1" url="${PATH2URL[$1]}" branch
  echo "=== $path"
  (
    cd "$dir"
    guard
    warn_dirt
    local gm=.gitmodules key depurl name spath dep
    if [ -f "$gm" ]; then
      while read -r key depurl; do
        dep="$(norm_url "$depurl")"
        [ -n "${FINAL[$dep]:-}" ] || continue # unmanaged vendor: leave alone
        name="${key#submodule.}"; name="${name%.url}"
        spath="$(git config -f "$gm" "submodule.$name.path")"
        bump_pin "$dir" "$spath" "${FINAL[$dep]}"
      done < <(git config -f "$gm" --get-regexp '^submodule\..*\.url$')
    fi
    if ! $DRY_RUN; then
      if $NO_PUSH; then
        commit_if_staged "chore: Bump dependencies"
      else
        nix_steps # commits the staged pin bump together with the relock
        git push origin "HEAD:$(repo_branch .)"
      fi
    fi
  )
  # Recorded AFTER the lock commit (and outside the subshell): dependents must
  # pin the rev that actually got pushed.
  if $DRY_RUN; then
    branch="$(repo_branch "$dir")"
    if git -C "$dir" rev-parse --verify -q "origin/$branch" >/dev/null; then
      FINAL[$url]="$(git -C "$dir" rev-parse "origin/$branch")"
    else
      FINAL[$url]="$(git -C "$dir" rev-parse HEAD)"
    fi
  else
    FINAL[$url]="$(git -C "$dir" rev-parse HEAD)"
  fi
}

do_root() {
  echo "=== $ROOT (root)"
  (
    cd "$ROOT"
    guard
    warn_dirt
    local path
    for path in "${TOPO[@]}"; do
      bump_pin "$ROOT" "$path" "${FINAL[${PATH2URL[$path]}]}"
    done
    if ! $DRY_RUN; then
      if $NO_PUSH; then
        commit_if_staged "chore: Bump dependencies"
      else
        nix_steps # commits the staged pin bump together with the relock
        # the root pushes to its OWN branch (v2 for the umbrella), never master
        git push origin "HEAD:$(repo_branch .)"
      fi
    fi
  )
}

preflight() {
  echo "--- preflight"
  ( cd "$ROOT" && guard && refuse_mid_rebase )
  if [ -e "$KW_NIX/.git" ]; then
    local u
    if u="$(git -C "$KW_NIX" rev-parse --verify -q '@{u}')" \
       && ! git -C "$KW_NIX" merge-base --is-ancestor HEAD "$u" 2>/dev/null; then
      echo "  !! $KW_NIX is not contained in its upstream — every flake locks"
      echo "     kw-nix from the forge, so this run would relock a stale kw-nix."
    fi
  fi
  local path dir pin head
  for path in "${!PATH2URL[@]}"; do
    dir="$ROOT/$path"
    if [ ! -e "$dir/.git" ]; then
      if $DRY_RUN; then
        echo "  !! $path is not initialized (would need --init)"
        continue
      fi
      $DO_INIT || die "top-level submodule $path is not initialized (pass --init)"
      git -C "$ROOT" submodule update --init -- "$path"
    fi
    ( cd "$dir" && guard && refuse_mid_rebase )
    pin="$(git -C "$ROOT" rev-parse -q --verify ":$path" || true)"
    head="$(git -C "$dir" rev-parse HEAD)"
    if [ "$pin" != "$head" ]; then
      echo "  note: $path checkout is ahead of its recorded pin — local commits"
      echo "        there will be rebased and PUBLISHED"
    fi
  done
}

load_managed "$ROOT"
[ ${#PATH2URL[@]} -gt 0 ] || die "no submodules found in $ROOT/.gitmodules"

if $PRINT_ORDER; then
  topo_paths "$ROOT"
  exit 0
fi

preflight

echo "--- sync (fetch + rebase onto remote tips)"
echo "=== root"
( cd "$ROOT" && sync_repo ) # root first: its gitlink drift never hits autostash
for path in "${!PATH2URL[@]}"; do
  if [ ! -e "$ROOT/$path/.git" ]; then continue; fi # dry-run over uninitialized
  echo "=== $path"
  ( cd "$ROOT/$path" && sync_repo )
done

# (Re)build the graph AFTER the sync: a rebase can change any .gitmodules.
load_managed "$ROOT"
TOPO_STR="$(topo_paths "$ROOT")"
mapfile -t TOPO <<<"$TOPO_STR"
echo "--- order: ${TOPO[*]}"

for path in "${TOPO[@]}"; do
  do_package "$path"
done
do_root

if $DRY_RUN; then
  echo "--- dry run complete (only remote-tracking refs were updated)"
else
  echo "--- fleet update complete"
fi
