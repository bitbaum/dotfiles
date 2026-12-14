#!/usr/bin/env bash
# Stop hook: "done" means the repo's `verify` passes, not that the model feels
# finished. Exit 2 blocks the stop and feeds the failure back to the model.
#
# Gates only when there is something of THIS work to check: a repo with a
# package.json `verify` script whose tree is dirty or whose HEAD is not yet on
# the default branch. A pass is cached by tree fingerprint, so a session that
# stops ten times on the same tree runs verify once.
#
# Brakes (a gate that can trap a session is worse than none):
#   - verify is bounded by STOP_VERIFY_TIMEOUT (default 130s, under the 150s
#     hook timeout in settings.json); a timeout lets the stop through, cached.
#   - at most STOP_VERIFY_MAX_BLOCKS blocks per session (default 3), then the
#     stop goes through with a note — a pre-existing red the agent cannot fix
#     must not hold the session hostage.
#   - no node_modules / command not found (127) = cannot verify here, not red.
#   - CLAUDE_STOP_VERIFY=0 turns it off; so does a repo file .claude/no-stop-verify.
#   - a repo GitHub checks is skipped: forge-ops tiers.conf marks it `github` or
#     `ghcheck`, and running its verify here would be the same check twice, on a
#     laptop shared by many sessions (2026-12-14).
#
# Replaces the no-op of 2026-06-11 (the old Loki bridge it exec'd is retired).

set -uo pipefail

input=$(cat)  # drain stdin first, so an early exit never SIGPIPEs the writer
[ "${CLAUDE_STOP_VERIFY:-1}" = "0" ] && exit 0
command -v jq >/dev/null || exit 0

cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
session=$(printf '%s' "$input" | jq -r '.session_id // "unknown"')
[ -n "$cwd" ] && [ -d "$cwd" ] || exit 0

root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -f "$root/.claude/no-stop-verify" ] && exit 0
[ -f "$root/package.json" ] || exit 0
jq -e '.scripts.verify' "$root/package.json" >/dev/null 2>&1 || exit 0

# Which repos GitHub checks. The list is forge-ops' own, so a repo moved back to
# the forge is gated here again without touching this hook.
tiers() {
  if [ -n "${STOP_VERIFY_TIERS:-}" ]; then cat "$STOP_VERIFY_TIERS"
  else git -C "${FORGE_OPS_DIR:-$HOME/dev/forge-ops}" show origin/main:tiers.conf
  fi 2>/dev/null
}
name=$(git -C "$root" remote get-url origin 2>/dev/null)
name=${name%/}; name=${name##*[/:]}; name=${name%.git}
if [ -n "$name" ]; then
  tier=$(tiers | awk -v r="$name" '$1 == r { print $2; exit }')
  case "$tier" in github | ghcheck) exit 0 ;; esac
fi

note() {  # shown to the user, does not block
  jq -nc --arg m "stop-verify: $1" '{systemMessage: $m}'
  exit 0
}

# Is there anything of this work to check?
dirty=$(git -C "$root" status --porcelain 2>/dev/null | head -1)
if [ -z "$dirty" ]; then
  base=""
  for ref in origin/HEAD origin/main origin/master; do
    git -C "$root" rev-parse -q --verify "$ref" >/dev/null 2>&1 && { base=$ref; break; }
  done
  [ -z "$base" ] && exit 0
  git -C "$root" merge-base --is-ancestor HEAD "$base" 2>/dev/null && exit 0
fi

[ -d "$root/node_modules" ] || note "skipped in ${root##*/} — no node_modules, cannot run verify here"

# Fingerprint = HEAD + tracked diff + untracked file contents.
fingerprint=$(
  {
    git -C "$root" rev-parse HEAD
    git -C "$root" diff HEAD --binary
    git -C "$root" ls-files -o --exclude-standard -z \
      | (cd "$root" && xargs -0 -r sha1sum 2>/dev/null)
  } | sha1sum | cut -c1-16
)

cache="${XDG_CACHE_HOME:-$HOME/.cache}/claude-stop-verify"
mkdir -p "$cache"
find "$cache" -type f -mtime +7 -delete 2>/dev/null
[ -f "$cache/pass-$fingerprint" ] && exit 0

pm=npm
[ -f "$root/pnpm-lock.yaml" ] && pm=pnpm
[ -f "$root/yarn.lock" ] && pm=yarn
command -v "$pm" >/dev/null || note "skipped in ${root##*/} — $pm not on PATH"

log="$cache/log-$fingerprint"
(cd "$root" && CI=1 timeout --kill-after=5 "${STOP_VERIFY_TIMEOUT:-130}" "$pm" run verify) >"$log" 2>&1
rc=$?

case $rc in
  0)   touch "$cache/pass-$fingerprint"; rm -f "$log"; exit 0 ;;
  124|137)
       touch "$cache/pass-$fingerprint"
       note "verify in ${root##*/} exceeded ${STOP_VERIFY_TIMEOUT:-130}s — not checked; run it before committing" ;;
  127) note "skipped in ${root##*/} — a verify step is not installed (exit 127)" ;;
esac

count_file="$cache/blocks-$session"
blocks=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$blocks" >"$count_file"
max=${STOP_VERIFY_MAX_BLOCKS:-3}
if [ "$blocks" -gt "$max" ]; then
  note "verify still RED in ${root##*/} after $max blocks — letting the stop through; say so in your report (log: $log)"
fi

{
  echo "Stop blocked ($blocks/$max): \`$pm run verify\` FAILS in $root (exit $rc)."
  echo "Fix it before calling this done. If the failure predates your change and is out of scope,"
  echo "say so plainly in your report instead of hiding it. Last 40 lines:"
  echo "----"
  tail -40 "$log"
} >&2
exit 2
