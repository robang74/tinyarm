#!/usr/bin/env bash
# What a guest sees of the machine, or the order of what is saved, may only change together
# with a higher machine_format: a machine that somebody has saved would go on in one that is
# not what it was, and nothing would refuse it. Compares src/tinyarm/guest-view.txt with that
# of the commit where this branch began, not of the last release: a number belongs to one
# change. Needs the history. docs/DEVELOPMENT.md, "Saved Machines", has the rules.
#
#   check-guest-view.sh [BASE]
#
# BASE is the branch that the change goes into (origin/$GITHUB_BASE_REF, or origin/master). A
# commit that is on it already is compared with the one before it.
set -euo pipefail

cd "$(dirname -- "$0")/.."
view=src/tinyarm/guest-view.txt
source=src/tinyarm/snapshot.zig
base=${1:-origin/${GITHUB_BASE_REF:-master}}

fail() {
  echo "GUEST_VIEW_FAIL $*" >&2
  exit 1
}

if ! tip=$(git rev-parse --verify --quiet "$base^{commit}") || ! from=$(git merge-base "$tip" HEAD); then
  fail "$base or the commit where this branch began is not here: fetch it (actions/checkout: fetch-depth: 0)"
fi
if [ "$from" = "$(git rev-parse HEAD)" ] && git diff --quiet HEAD -- $view; then
  from=$(git rev-parse --verify --quiet 'HEAD^') || fail "the commit before this one is not here: fetch it (actions/checkout: fetch-depth: 0)"
  tip=$from
fi

# The introduction, the number and the list of what is loaded are not the machine.
machine() { sed -n '/^== /,$p'; }
format() { sed -n 's/^machine_format \([0-9][0-9]*\)$/\1/p' | head -1; }
at() { git show "$1:$view"; }

is=$(format < $view)
[ -n "$is" ] || fail "$view has no line machine_format"
if ! git cat-file -e "$from:$view" 2>/dev/null; then
  echo "GUEST_VIEW_OK ${from:0:12} has no $view: this change brings it, with machine_format $is"
  exit
fi
was=$(at "$from" | format)
[ "$is" -ge "$was" ] || fail "machine_format went down, from $was at ${from:0:12} to $is"
if cmp -s <(at "$from" | machine) <(machine < $view); then
  echo "GUEST_VIEW_OK the machine is what it was at ${from:0:12}, machine_format $is"
  exit
fi

echo "What a guest sees of the machine is not what it was at ${from:0:12}, machine_format $was:"
diff <(at "$from" | machine) <(machine < $view) | sed -n '1,40p' || true
if [ "$is" = "$was" ]; then
  fail "$view has changed, and machine_format is still $was: raise it in $source, and decide there which older formats still load (docs/DEVELOPMENT.md, \"Saved Machines\")"
fi
# Somebody else may have taken the number since.
if git cat-file -e "$tip:$view" 2>/dev/null; then
  taken=$(at "$tip" | format)
  if [ "$is" -le "$taken" ] && ! cmp -s <(at "$tip" | machine) <(machine < $view); then
    fail "$base has another machine with machine_format $taken by now: merge it and take the next number"
  fi
fi
echo "GUEST_VIEW_OK machine_format went up from $was to $is. This version loads: $(sed -n 's/^loads //p' $view), and before: $(at "$from" | sed -n 's/^loads //p')"
