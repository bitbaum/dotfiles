#!/usr/bin/env bash
# Tests for the SessionStart hook's drift section: a fresh cache is shown, a
# stale one says so, and a missing one is named — never silence, because a
# sensor that goes quiet reads exactly like a fleet that is clean.

set -uo pipefail
HOOK="${1:-$(dirname "$0")/../session-start.sh}"
[ -f "$HOOK" ] || { echo "hook not found: $HOOK" >&2; exit 1; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home/dev/dotfiles/scripts" "$tmp/cache"
printf '#!/bin/sh\necho "AGENTS RUNNING (stub)"\n' >"$tmp/home/dev/dotfiles/scripts/fleet-status.sh"
chmod +x "$tmp/home/dev/dotfiles/scripts/fleet-status.sh"
fail=0

ctx() { HOME="$tmp/home" XDG_CACHE_HOME="$tmp/cache" bash "$HOOK" </dev/null | jq -r .hookSpecificOutput.additionalContext; }
expect() {  # $1 label, $2 grep -E pattern that must match, $3 optional pattern that must NOT
  local out; out=$(ctx)
  if printf '%s' "$out" | grep -qE "$2" && { [ -z "${3:-}" ] || ! printf '%s' "$out" | grep -qE "$3"; }; then echo "  ok   $1"
  else echo "  FAIL $1"; printf '%s\n' "$out" | sed 's/^/       /'; fail=1; fi
}

expect "no cache: named, not silent" "no drift cache at"
printf 'as of now\ndrift: 1 of 52 repos out of step\n  evig  box: evig@abc, 2 behind\n' >"$tmp/cache/fleet-drift.txt"
expect "fresh cache: shown with the agents" "AGENTS RUNNING.*|evig@abc, 2 behind" "stale:"
expect "fresh cache: the drift line itself" "evig@abc, 2 behind" "stale:"
touch -d '5 hours ago' "$tmp/cache/fleet-drift.txt"
expect "stale cache: flagged with its age" "stale: 5 h old"

exit $fail
