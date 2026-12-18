#!/usr/bin/env bash
# Tests for runner/wheelhouse-runner.sh with fake `gh` and `herdr` on the PATH.
# The fakes log every call and answer from fixture files, so each test checks the
# runner's decisions (which story, which commands, merge or escalate) without a network.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
RUNNER="$REPO/runner/wheelhouse-runner.sh"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
passed=0
failed=0

mkdir -p "$WORK/bin"

# Fake gh: logs one line per call to $FAKE/gh.log and answers from $FAKE/<fixture>.
cat >"$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s ' "$@" | tr '\n' '|' >>"$FAKE/gh.log"; printf '\n' >>"$FAKE/gh.log"
[ -f "$FAKE/gh-fail" ] && exit 1
fixture() { if [ -f "$FAKE/$1" ]; then cat "$FAKE/$1"; fi; }
case "$1 $2" in
  "issue list") fixture epics ;;
  "issue view")
    case "$*" in
      *"--json body"*)
        # epic-read-fails: the epic reads fine the first time (story pick) and fails after the merge
        if [ -f "$FAKE/epic-read-fails" ]; then
          echo x >>"$FAKE/body-reads"
          [ "$(wc -l <"$FAKE/body-reads")" -gt 1 ] && exit 1
        fi
        if [ -f "$FAKE/merged" ] && [ -f "$FAKE/body-$3-after-merge" ]; then
          fixture "body-$3-after-merge"
          exit 0
        fi
        fixture "body-$3" ;;
      *"--json state,labels"*) fixture "info-$3" ;;
      *"--json labels"*)
        # hold-before-merge: the story gets `needs-human` after both phases (third labels read)
        echo x >>"$FAKE/label-reads"
        if [ -f "$FAKE/hold-before-merge" ] && [ "$(wc -l <"$FAKE/label-reads")" -ge 3 ]; then echo needs-human; else fixture "labels-$3"; fi ;;
      *"--json state"*) fixture "state-$3" ;;
    esac ;;
  "pr list") fixture pr ;;
  "pr view")
    case "$*" in
      *headRefOid*)
        # head-moves: the PR gets a new commit after the runner captured the first one
        echo x >>"$FAKE/head-reads"
        [ -f "$FAKE/head-read-fails" ] && [ "$(wc -l <"$FAKE/head-reads")" -gt 1 ] && exit 1
        if [ -f "$FAKE/head-moves" ] && [ "$(wc -l <"$FAKE/head-reads")" -gt 1 ]; then echo def456; else echo abc123; fi ;;
      *"--json state"*) if [ -f "$FAKE/pr-state" ]; then cat "$FAKE/pr-state"; else echo MERGED; fi ;;
    esac ;;
  "pr merge") [ -f "$FAKE/merge-fails" ] && exit 1; : >"$FAKE/merged" ;;
  api\ repos/*/issues/*) n=${2##*/}; if [ -f "$FAKE/assoc-$n" ]; then cat "$FAKE/assoc-$n"; else echo OWNER; fi ;;
  api\ repos/*/commits/*/check-runs | "api --paginate")
    case "$*" in
      *check-runs*) [ -f "$FAKE/checks-unreadable" ] && exit 1; fixture checks ;;
      *"/status"*)
        [ -f "$FAKE/statuses-unreadable" ] && exit 1
        if [ -f "$FAKE/statuses-after-poll" ] && [ -f "$FAKE/clock" ]; then
          fixture statuses-after-poll
        else
          fixture statuses
        fi ;;
    esac ;;
esac
exit 0
EOF

# Fake herdr: logs one line per call to $FAKE/herdr.log; failures are switched on by fixture files.
cat >"$WORK/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '%s ' "$@" >>"$FAKE/herdr.log"; printf '\n' >>"$FAKE/herdr.log"
case "$1 $2" in
  "status server") [ -f "$FAKE/herdr-down" ] && exit 1; echo '{"server":"running"}' ;;
  "workspace create") echo '{"result":{"workspace":{"workspace_id":"w9","label":"x"},"tab":{"tab_id":"w9:t1"},"root_pane":{"pane_id":"w9:p1","workspace_id":"w9"}}}' ;;
  "agent prompt")
    if [ -f "$FAKE/prompt-timeout" ]; then echo '{"error":{"code":"timeout","message":"timed out"}}' >&2; exit 1; fi
    printf '{"result":{"agent":{"name":"%s","agent_status":"%s"}}}\n' "$3" "$(cat "$FAKE/agent-status" 2>/dev/null || echo idle)" ;;
esac
exit 0
EOF
# Polling advances a fixture clock instead of waiting in real time.
cat >"$WORK/bin/date" <<'EOF'
#!/usr/bin/env bash
[ "$1" = +%s ] || exit 2
if [ -f "$FAKE/clock" ]; then cat "$FAKE/clock"; else echo 0; fi
EOF
cat >"$WORK/bin/sleep" <<'EOF'
#!/usr/bin/env bash
now=$(date +%s)
printf '%s\n' "$((now + $1))" >"$FAKE/clock"
EOF
chmod +x "$WORK/bin/gh" "$WORK/bin/herdr" "$WORK/bin/date" "$WORK/bin/sleep"

# scenario NAME: a fresh fixture directory with an autopilot epic #20 whose only open story is #13
# and a green PR #7 that closes it. Tests then change the fixtures they care about.
scenario() {
  FAKE="$WORK/$1"
  mkdir -p "$FAKE"
  : >"$FAKE/gh.log"
  : >"$FAKE/herdr.log"
  printf '20\n' >"$FAKE/epics"
  printf '## Stories\n- [ ] #13 Shout the greeting (risk: low)\n' >"$FAKE/body-20"
  printf 'OPEN story\n' >"$FAKE/info-13"
  printf 'CLOSED\n' >"$FAKE/state-13"
  printf '7\n' >"$FAKE/pr"
  printf 'pass pass\n' >"$FAKE/checks"
  export FAKE
}

run() {
  local token=test-session-token
  [ -f "$FAKE/no-token" ] && token=""
  PATH="$WORK/bin:$PATH" WHEELHOUSE_RUNNER_CI_POLL=60 WHEELHOUSE_SESSION_TOKEN="$token" \
    bash "$RUNNER" --repo o/r --workdir "$WORK" "$@" >"$FAKE/out" 2>&1
  echo $? >"$FAKE/rc"
}

# check NAME CONDITION_COMMAND...: counts a pass when the command succeeds.
check() {
  local name=$1
  shift
  if "$@"; then passed=$((passed + 1)); else
    printf 'FAIL: %s\n  gh: %s\n  herdr: %s\n  out: %s\n' "$name" "$(cat "$FAKE/gh.log")" "$(cat "$FAKE/herdr.log")" "$(cat "$FAKE/out")"
    failed=$((failed + 1))
  fi
}
has() { grep -qF -- "$2" "$FAKE/$1"; }
lacks() { ! grep -qF -- "$2" "$FAKE/$1"; }
line_of() { grep -nF -- "$2" "$FAKE/$1" | head -n 1 | cut -d: -f1; }

# 1. ignores a repo with no `autopilot` epic: starts no session, merges nothing
scenario no-epic
: >"$FAKE/epics"
run
check "1 no epic: no session" test ! -s "$FAKE/herdr.log"
check "1 no epic: no merge" lacks gh.log "pr merge"

# 2. picks the first open, unticked story of the `autopilot` epic
scenario pick
printf '## Stories\n- [x] #10 Done\n- [ ] #11 Closed but unticked\n- [ ] #12 Waiting for a human\n- [ ] #13 Next\n- [ ] #14 Later\n' >"$FAKE/body-20"
printf 'CLOSED \n' >"$FAKE/info-11"
printf 'OPEN story,needs-human\n' >"$FAKE/info-12"
printf 'OPEN story\n' >"$FAKE/info-14"
run
check "2 picks #13" has herdr.log "agent prompt wh-13-0 /story #13 unattended"
for n in 10 11 12 14; do check "2 skips #$n" lacks herdr.log "#$n "; done

# 3. starts Claude Code in a herdr pane and sends `/story #n` then `/deliver #n` with the
#    unattended argument, every wait with a timeout
scenario session
run
check "3 workspace in the workdir, no focus" has herdr.log "workspace create --cwd $WORK --label wheelhouse #13 --no-focus"
check "3 starts Claude Code in that pane" has herdr.log "agent start wh-13-0 --kind claude --pane w9:p1 -- --dangerously-skip-permissions"
check "3 sends /story with a timeout" has herdr.log "agent prompt wh-13-0 /story #13 unattended --wait --timeout "
check "3 sends /deliver with a timeout" has herdr.log "agent prompt wh-13-0 /deliver #13 unattended --wait --timeout "
check "3 the agent name is unique per run" has herdr.log "agent start wh-13-0 "
check "3 /story before /deliver" test "$(line_of herdr.log "/story #13")" -lt "$(line_of herdr.log "/deliver #13")"

# 4. green PR: merges it, ticks the story in the epic, closes it and comments engine, driver and outcome
scenario green
printf 'OPEN\n' >"$FAKE/state-13"
run
check "4 exits 0" test "$(cat "$FAKE/rc")" = 0
check "4 merges PR #7" has gh.log "pr merge 7 -R o/r --squash --match-head-commit abc123"
check "4 ticks #13 in the epic" has gh.log "- [x] #13 Shout the greeting"
check "4 closes #13" has gh.log "issue close 13 -R o/r"
check "4 comments the outcome" has gh.log "engine: claude · driver: herdr · outcome: merged"
check "4 no needs-human" lacks gh.log "needs-human"

# 5. red CI: merges nothing, labels `needs-human` and comments the reason
scenario red
printf 'fail pass\n' >"$FAKE/checks"
run
check "5 no merge" lacks gh.log "pr merge"
check "5 labels needs-human" has gh.log "issue edit 13 -R o/r --add-label needs-human"
check "5 says why" has gh.log "CI is red on PR #7"
check "5 exits non-zero" test "$(cat "$FAKE/rc")" != 0

# 6. no PR after the session: labels `needs-human` with the reason
scenario no-pr
: >"$FAKE/pr"
run
check "6 no merge" lacks gh.log "pr merge"
check "6 labels needs-human" has gh.log "issue edit 13 -R o/r --add-label needs-human"
check "6 says why" has gh.log "without an open PR that closes #13"

# 7. herdr unreachable or a wait times out: labels `needs-human`, merges nothing
scenario herdr-down
: >"$FAKE/herdr-down"
run
check "7 herdr down: no session" lacks herdr.log "workspace create"
check "7 herdr down: labels needs-human" has gh.log "issue edit 13 -R o/r --add-label needs-human"
check "7 herdr down: says why" has gh.log "herdr does not answer"
check "7 herdr down: no merge" lacks gh.log "pr merge"
scenario timeout
: >"$FAKE/prompt-timeout"
run
check "7 timeout: labels needs-human" has gh.log "issue edit 13 -R o/r --add-label needs-human"
check "7 timeout: says which phase" has gh.log "\`/story\` did not finish"
check "7 timeout: no /deliver" lacks herdr.log "/deliver"
check "7 timeout: no merge" lacks gh.log "pr merge"

# Added after review round 1 (pending the owner's approval of the amended list):

# 11. a session that stops and labels the story `needs-human`: no next phase, merges nothing
scenario session-stops
printf 'needs-human\n' >"$FAKE/labels-13"
run
check "11 sends /story" has herdr.log "/story #13 unattended"
check "11 no /deliver" lacks herdr.log "/deliver"
check "11 no merge" lacks gh.log "pr merge"
check "11 says why" has gh.log "The session stopped during \`/story\`"

# 12. an agent left waiting at a question or approval: labels `needs-human` with that reason
scenario blocked
printf 'blocked\n' >"$FAKE/agent-status"
run
check "12 no /deliver" lacks herdr.log "/deliver"
check "12 no merge" lacks gh.log "pr merge"
check "12 says why" has gh.log "waiting at a question or an approval"

# 13. gh failing (auth, network): an error exit, no session, no silent "nothing to do"
scenario gh-fails
: >"$FAKE/gh-fail"
run
check "13 exits 2" test "$(cat "$FAKE/rc")" = 2
check "13 no session" test ! -s "$FAKE/herdr.log"
check "13 says so" grep -qF "gh could not list" "$FAKE/out"

# Added for option B, the owner's security choice (2026-12-17):

# 14. ignores an epic or a story written by an outsider (not OWNER, MEMBER or COLLABORATOR)
scenario outsider-epic
printf 'NONE\n' >"$FAKE/assoc-20"
run
check "14 outsider epic: no session" test ! -s "$FAKE/herdr.log"
check "14 outsider epic: no merge" lacks gh.log "pr merge"
scenario outsider-story
printf '## Stories\n- [ ] #13 From an outsider\n- [ ] #14 From the owner\n' >"$FAKE/body-20"
printf 'NONE\n' >"$FAKE/assoc-13"
printf 'OPEN story\n' >"$FAKE/info-14"
run
check "14 outsider story: skipped" lacks herdr.log "#13 "
check "14 outsider story: picks the next" has herdr.log "/story #14 unattended"

# 15. with a token limited to the repo, the session gets it for gh and git; without one, a warning
# (Owner, 2026-12-17: the limited token is optional for now; without it the run goes on with a warning.)
scenario no-token
: >"$FAKE/no-token"
run
check "15 no token: still delivers" has gh.log "pr merge 7 -R o/r --squash --match-head-commit abc123"
check "15 no token: warns" grep -qF "no WHEELHOUSE_SESSION_TOKEN" "$FAKE/out"
check "15 no token: no token passed" lacks herdr.log "GH_TOKEN"
scenario token
run
check "15 token: gh in the session uses it" has herdr.log "--env GH_TOKEN=test-session-token"
check "15 token: git uses gh's credentials" has herdr.log "--env GIT_CONFIG_KEY_0=credential.helper --env GIT_CONFIG_VALUE_0= --env GIT_CONFIG_KEY_1=credential.helper --env GIT_CONFIG_VALUE_1=!gh auth git-credential"

# Added after the owner's question about apps and outsiders writing on PRs (2026-12-17):

# 16. only a PR from a branch of the repo counts, never a fork PR that says it closes the story
#     (the fake gh can't run jq, so this checks the query the runner sends)
scenario fork-pr
run
check "16 asks whether the PR comes from a fork" has gh.log "isCrossRepository"
check "16 keeps only same-repo PRs" has gh.log ".isCrossRepository == false and any(.closingIssuesReferences[]; .number == 13"
check "16 the closed issue must be in this repo" has gh.log '(.repository.owner.login + "/" + .repository.name) | ascii_downcase) == ("o/r" | ascii_downcase)'


# Added after CodeRabbit's review of #46 (2026-12-17):

# 17. two candidate PRs: merges nothing and asks
scenario two-prs
printf '7\n8\n' >"$FAKE/pr"
run
check "17 no merge" lacks gh.log "pr merge"
check "17 says why" has gh.log "More than one open PR closes #13 (7 8)"

# 18. the PR changed after its checks or sits in a merge queue: needs-human, nothing ticked
scenario merge-fails
: >"$FAKE/merge-fails"
run
check "18 merge refused: says why" has gh.log "may have changed after its checks passed"
check "18 merge refused: epic untouched" lacks gh.log "- [x] #13"
scenario queued
printf 'OPEN\n' >"$FAKE/pr-state"
run
check "18 queued: says why" has gh.log "is not merged yet"
check "18 queued: says it may still merge" has gh.log "GitHub may still merge it on its own"
check "18 queued: epic untouched" lacks gh.log "- [x] #13"

# 19. bookkeeping after a merge fails: says the PR is merged, never "Nothing was merged"
scenario epic-read-fails
: >"$FAKE/epic-read-fails"
run
check "19 merged first" has gh.log "pr merge 7"
check "19 says the PR is merged" has gh.log "PR #7 is already merged"
check "19 never claims nothing was merged" lacks gh.log "Nothing was merged"
check "19 epic body not overwritten" lacks gh.log "issue edit 20"

# 20. invalid timeouts are rejected before any work
scenario bad-timeout
PATH="$WORK/bin:$PATH" WHEELHOUSE_SESSION_TOKEN=t bash "$RUNNER" --repo o/r --workdir "$WORK" --ci-timeout 08 >"$FAKE/out" 2>&1
check "20 exits 2" test $? = 2
check "20 no GitHub calls" test ! -s "$FAKE/gh.log"

# Added after CodeRabbit's second review of #46 (2026-12-17):

# 21. a new commit lands on the PR while its checks run: merges nothing
scenario head-moves
: >"$FAKE/head-moves"
run
check "21 no merge" lacks gh.log "pr merge"
check "21 says why" has gh.log "got new commits while its checks ran"

# Added after CodeRabbit's third review of #46 (2026-12-17):

# 22. reading the PR's head fails after the checks: a runner error, not a needs-human
scenario head-read-fails
: >"$FAKE/head-read-fails"
run
check "22 exits 2" test "$(cat "$FAKE/rc")" = 2
check "22 no merge" lacks gh.log "pr merge"
check "22 no needs-human" lacks gh.log "needs-human"

# 23. a person puts the story on hold while the checks run: merges nothing
scenario hold
: >"$FAKE/hold-before-merge"
run
check "23 no merge" lacks gh.log "pr merge"
check "23 says why" has gh.log "while its checks ran."

# 24. the checks are read for the captured commit, so a head that moves and comes back can't lend its results
scenario sha-bound
run
check "24 check runs of the captured commit, every page" has gh.log "api --paginate repos/o/r/commits/abc123/check-runs"
check "24 statuses of the captured commit, every page" has gh.log "api --paginate repos/o/r/commits/abc123/status"
check "24 never the PR's current checks" lacks gh.log "pr checks"
scenario red-status
printf 'fail\n' >"$FAKE/statuses"
run
check "24 a red commit status blocks the merge" lacks gh.log "pr merge"
scenario red-on-page-two
printf 'pass pass\nfail\n' >"$FAKE/checks"
run
check "24 a red check on a later page blocks the merge" lacks gh.log "pr merge"

# 25. either checks read fails: a runner error (exit 2), no merge, no label
for which in checks statuses; do
  scenario "$which-unreadable"
  : >"$FAKE/$which-unreadable"
  run
  check "25 $which unreadable: exits 2" test "$(cat "$FAKE/rc")" = 2
  check "25 $which unreadable: no merge" lacks gh.log "pr merge"
  check "25 $which unreadable: no needs-human" lacks gh.log "needs-human"
done

# 26. A passing check does not override a pending status; both are read again before merging.
scenario pending-then-green
printf 'pending\n' >"$FAKE/statuses"
printf 'pass\n' >"$FAKE/statuses-after-poll"
run --ci-timeout 2
check "26 polls for the pending status" test "$(cat "$FAKE/clock" 2>/dev/null)" = 60
check "26 reads checks on both polls" test "$(grep -cF 'api --paginate repos/o/r/commits/abc123/check-runs' "$FAKE/gh.log")" = 2
check "26 merges once the status passes" has gh.log "pr merge 7 -R o/r --squash --match-head-commit abc123"
check "26 exits 0" test "$(cat "$FAKE/rc")" = 0

# 27. Pending or missing CI results reach the deadline without merging or closing the workspace.
for result in pending missing; do
  scenario "ci-$result"
  if [ "$result" = pending ]; then printf 'pending\n' >"$FAKE/statuses"; else : >"$FAKE/checks"; fi
  run --ci-timeout 1
  check "27 $result: reaches the deadline" test "$(cat "$FAKE/clock" 2>/dev/null)" = 60
  check "27 $result: exits 1" test "$(cat "$FAKE/rc")" = 1
  check "27 $result: no merge" lacks gh.log "pr merge"
  check "27 $result: labels the story" has gh.log "issue edit 13 -R o/r --add-label needs-human"
  check "27 $result: explains the timeout" has gh.log "The checks on PR #7 did not pass within 1 min"
  check "27 $result: keeps the workspace" lacks herdr.log "workspace close"
done

# 28. Tick only the selected story in the latest epic body, preserving a later edit.
scenario epic-edited-during-delivery
printf '## Stories\n- [ ] #13\n- [ ] #130 Later\n\nNew epic notes\n' >"$FAKE/body-20-after-merge"
run
check "28 uses the latest body and preserves #130" has gh.log \
  'issue edit 20 -R o/r --body ## Stories|- [x] #13|- [ ] #130 Later||New epic notes'
check "28 does not close an already closed story" lacks gh.log "issue close"
check "28 closes the finished workspace" has herdr.log "workspace close w9"
check "28 exits 0" test "$(cat "$FAKE/rc")" = 0

# 29. A failed result takes precedence even when another service is still pending.
scenario red-with-pending
printf 'pending\n' >"$FAKE/checks"
printf 'fail\n' >"$FAKE/statuses"
run --ci-timeout 1
check "29 does not wait on the pending check" test ! -e "$FAKE/clock"
check "29 explains the failure" has gh.log "CI is red on PR #7"
check "29 does not merge" lacks gh.log "pr merge"

printf '%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
