#!/usr/bin/env bash
# Tests for the Stop hook's verify gate. It must block in exactly one case —
# this work is red — and let every other stop through, because a gate that
# traps a session (no deps, a slow suite, a red it cannot fix) is worse than none.

set -uo pipefail

HOOK="${1:-$(dirname "$0")/../stop.sh}"
[ -f "$HOOK" ] || { echo "hook not found: $HOOK" >&2; exit 1; }
command -v npm >/dev/null || { echo "npm required" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export XDG_CACHE_HOME="$tmp/cache"
export STOP_VERIFY_TIERS="$tmp/tiers.conf"
printf 'onhub github # c\nonboth ghcheck\nonforge light\n' >"$STOP_VERIFY_TIERS"
fail=0
git() { command git -c core.hooksPath=/dev/null "$@"; }  # no global commit hooks in fixtures
# Fixtures commit, and a CI runner has no git identity: without one every commit
# fails, HEAD never exists, and the gate is tested against repos it never sees.
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

repo() {  # $1 = name, $2 = verify script ("" = none); makes a repo whose HEAD is on origin
  local d="$tmp/$1"
  git init -q "$d" && git -C "$d" commit -q --allow-empty -m init
  git -C "$d" update-ref refs/remotes/origin/main HEAD
  if [ -n "$2" ]; then jq -n --arg v "$2" '{name:"t",scripts:{verify:$v}}' >"$d/package.json"
  else echo '{"name":"t"}' >"$d/package.json"; fi
  mkdir -p "$d/node_modules"
  echo "$d"
}

run() {  # $1 = expected exit, $2 = label, $3 = cwd, $4 = session
  local got
  jq -nc --arg c "$3" --arg s "${4:-s1}" '{cwd:$c, session_id:$s}' \
    | bash "$HOOK" >/dev/null 2>"$tmp/err"
  got=$?
  if [ "$got" = "$1" ]; then echo "  ok   exit $got  $2"
  else echo "  FAIL want $1 got $got  $2"; sed 's/^/       /' "$tmp/err"; fail=1; fi
}

r=$(repo pass "true");           run 0 "untracked change + green verify" "$r"
r=$(repo red "exit 1");          git -C "$r" add -A && git -C "$r" commit -qm x && git -C "$r" update-ref refs/remotes/origin/main HEAD
                                 run 0 "HEAD already on origin/main: nothing of ours to check" "$r"
                                 git -C "$r" commit -q --allow-empty -m mine
                                 run 2 "unpushed commit + red verify blocks" "$r"
                                 run 2 "second stop still blocks" "$r"
                                 run 2 "third stop still blocks" "$r"
                                 run 0 "fourth stop goes through (block cap)" "$r"
                                 run 2 "a different session gets its own cap" "$r" s2
r=$(repo slow "sleep 5");        STOP_VERIFY_TIMEOUT=1 run 0 "timeout lets the stop through" "$r"
r=$(repo nodeps "exit 1");       rmdir "$r/node_modules"; run 0 "no node_modules: cannot verify, not red" "$r"
r=$(repo missing "nosuchcmd-xyz"); run 0 "verify step not installed (127)" "$r"
r=$(repo none "");               run 0 "no verify script" "$r"
r=$(repo optout "exit 1");       mkdir -p "$r/.claude" && touch "$r/.claude/no-stop-verify"; run 0 "repo opt-out file" "$r"
r=$(repo env "exit 1");          CLAUDE_STOP_VERIFY=0 run 0 "CLAUDE_STOP_VERIFY=0" "$r"
for t in "onhub 0 GitHub checks it: not run here" "onboth 0 GitHub checks and builds it" "onforge 2 the forge checks it: still gated"; do
  read -r n want label <<<"$t"
  r=$(repo "$n-wt" "exit 1"); git -C "$r" remote add origin "https://git.example.invalid/bitbaum/$n.git"
  run "$want" "$label" "$r" "tier-$n"
done
mkdir -p "$tmp/plain";           run 0 "not a git repo" "$tmp/plain"

# A pass is cached by fingerprint: flip the script to red WITHOUT changing the
# tree is impossible, so prove the cache by counting runs instead.
r=$(repo cached "echo x >> \"$tmp/runs\"")
run 0 "first green run" "$r"; run 0 "same tree, cached" "$r"
[ "$(wc -l <"$tmp/runs")" = 1 ] && echo "  ok   verify ran once for one tree" \
  || { echo "  FAIL verify ran $(wc -l <"$tmp/runs") times for one tree"; fail=1; }
echo change >"$r/f"; run 0 "tree changed, reruns" "$r"
[ "$(wc -l <"$tmp/runs")" = 2 ] && echo "  ok   a changed tree re-verifies" \
  || { echo "  FAIL changed tree did not re-verify"; fail=1; }

exit $fail
