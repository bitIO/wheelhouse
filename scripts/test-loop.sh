#!/usr/bin/env bash
# Tests for runner/wheelhouse-loop.sh with a fake runner and real throwaway git repositories.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
passed=0
failed=0
check() {
  local name=$1
  shift
  if "$@"; then passed=$((passed + 1)); else
    printf 'FAIL: %s\n  calls: %s\n  out: %s\n' "$name" "$(cat "$WORK/calls" 2>/dev/null)" "$(cat "$WORK/out")"
    failed=$((failed + 1))
  fi
}

# The loop next to a fake runner that logs its arguments, the token it sees and the branch of the clone.
mkdir -p "$WORK/runner"
cp "$REPO/runner/wheelhouse-loop.sh" "$WORK/runner/"
cat >"$WORK/runner/wheelhouse-runner.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s token=%s branch=%s\n' "$*" "${GH_TOKEN:-none}" "$(git -C "$4" branch --show-current)" >>"$CALLS"
case "$*" in *broken/one*) exit 1 ;; esac
exit 0
FAKE

# An origin with a main branch, and a clone left on a story branch by a previous session.
git init -q -b main "$WORK/origin"
git -C "$WORK/origin" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git clone -q "$WORK/origin" "$WORK/clone"
git -C "$WORK/clone" checkout -q -b feat/old-story
git -C "$WORK/origin" -c user.name=t -c user.email=t@t commit -q --allow-empty -m newer
git clone -q "$WORK/origin" "$WORK/clone2"

cat >"$WORK/repos" <<LIST
# repositories in autopilot

o/first $WORK/clone
broken/one $WORK/clone2
o/third $WORK/clone2
LIST
printf 'export GH_TOKEN=from-env-file\n' >"$WORK/env"

CALLS="$WORK/calls" WHEELHOUSE_ENV_FILE="$WORK/env" bash "$WORK/runner/wheelhouse-loop.sh" "$WORK/repos" >"$WORK/out" 2>&1
rc=$?
export CALLS="$WORK/calls"

# 1. runs the runner once per listed repository, skipping blank lines and comments
check "1 three runs" test "$(wc -l <"$WORK/calls" | tr -d ' ')" = 3
check "1 right arguments" grep -qF -- "--repo o/first --workdir $WORK/clone " "$WORK/calls"
# 2. a failing repository doesn't stop the others, and the loop exits 1
check "2 the third still runs" grep -qF -- "--repo o/third" "$WORK/calls"
check "2 exits 1" test "$rc" = 1
# 3. puts the clone back on its default branch and pulls it before running
check "3 back on main" grep -qF -- "--repo o/first --workdir $WORK/clone token=from-env-file branch=main" "$WORK/calls"
check "3 pulled" test "$(git -C "$WORK/clone" log --oneline | wc -l | tr -d ' ')" = 2
# 4. sources the env file before the runs
check "4 token from the env file" grep -qF "token=from-env-file" "$WORK/calls"

printf '%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
