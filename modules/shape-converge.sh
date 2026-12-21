# SPDX-License-Identifier: MIT OR Apache-2.0
# nixstorage-shape-converge -- the runtime half of modules/shape-converge.nix.
# Sets the declared recordsize/compression/properties on datasets that already
# exist. It only ever lists datasets and sets properties: a declared dataset
# that is absent is logged and left alone.
#
# No shebang line on purpose: shape-converge.nix wraps this file with
# `pkgs.writeShellScriptBin`, which supplies its own.
#
# Deliberately `set -u` only, NOT `set -e`/`pipefail`, same reasoning as
# reconcile.sh: one dataset that refuses a property, or vanishes mid-run, must
# cost this run one logged line, not the convergence of every dataset queued
# behind it. `-u` still catches a mistyped variable that would silently expand
# to nothing.
set -u

CFG="${NIXSTORAGE_SHAPE_CONFIG:-/etc/nixstorage/shape.json}"
DRYRUN=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRYRUN=1 ;;
    *)
      echo "nixstorage-shape-converge: unknown argument '$arg' (only --dry-run is recognized)" >&2
      exit 2
      ;;
  esac
done
[ "${NIXSTORAGE_SHAPE_DRYRUN:-0}" = "1" ] && DRYRUN=1

LOG() { echo "nixstorage-shape-converge: $*" >&2; }

[ -r "$CFG" ] || { LOG "FATAL: $CFG missing or unreadable -- nothing to converge against"; exit 1; }
jq -e '(.datasets | type == "object") and (.unclassed | type == "array") and (.prune | type == "array")' \
  "$CFG" >/dev/null 2>&1 || { LOG "FATAL: $CFG is not a valid shape model"; exit 1; }
J() { jq -r "$@" "$CFG"; }

[ "$DRYRUN" = "1" ] && LOG "DRY RUN -- printing the plan, changing nothing"

mapfile -t PRUNE < <(J '.prune[]')
mapfile -t UNCLASSED < <(J '.unclassed[]')
# `keys` sorts, so an ancestor always comes before its descendants: a declared
# descendant's own values win over the compression an ancestor's walk gave it.
mapfile -t DATASETS < <(J '.datasets | keys[]')

# Is $1 equal to $2, or below it?
under() { [[ "$1" == "$2" || "$1" == "$2"/* ]]; }

# Prune entries are filesystem paths, as in reconcile.sh; dataset "tank/x" is
# matched as "/tank/x".
is_pruned() {
  local p
  for p in "${PRUNE[@]}"; do
    under "/$1" "${p%/}" && return 0
  done
  return 1
}

# Does the walk from dataset $1 reach $2 only through a `class = null` dataset
# declared below $1? Such a subtree keeps whatever its own owner gave it.
is_held() {
  local u
  for u in "${UNCLASSED[@]}"; do
    [[ "$u" == "$1"/* ]] && under "$2" "$u" && return 0
  done
  return 1
}

FAILED=0
run() {
  if [ "$DRYRUN" = "1" ]; then
    LOG "PLAN $*"
  elif "$@"; then
    LOG "$*"
  else
    LOG "FAILED: $* -- continuing"
    FAILED=$((FAILED + 1))
  fi
}

for ds in "${DATASETS[@]}"; do
  if is_pruned "$ds"; then
    LOG "dataset $ds is under a prune path -- not touched"
    continue
  fi
  if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
    LOG "dataset $ds declared but absent -- skip (not this script's job to provision it)"
    continue
  fi

  recordsize=$(J --arg d "$ds" '.datasets[$d].recordsize')
  compression=$(J --arg d "$ds" '.datasets[$d].compression')
  run zfs set recordsize="$recordsize" compression="$compression" "$ds"

  while IFS= read -r property; do
    [ -n "$property" ] && run zfs set "$property" "$ds"
  done < <(J --arg d "$ds" '.datasets[$d].properties | to_entries[] | "\(.key)=\(.value)"')

  [ "$(J --arg d "$ds" '.datasets[$d].children')" = "reconcile" ] || continue

  # `zfs set` has no recursive flag, so walk the descendants. Compression ONLY:
  # recordsize and the extra properties are never pushed down. Walking one
  # dataset at a time is also what keeps a pruned subtree out of reach.
  while IFS= read -r child; do
    [ "$child" = "$ds" ] && continue
    if is_pruned "$child"; then
      LOG "dataset $child is under a prune path -- not touched"
      continue
    fi
    is_held "$ds" "$child" && continue
    run zfs set compression="$compression" "$child"
  done < <(zfs list -H -o name -t filesystem,volume -r "$ds")
done

if [ "$FAILED" -gt 0 ]; then
  LOG "done, $FAILED zfs set call(s) failed"
else
  LOG "done"
fi
