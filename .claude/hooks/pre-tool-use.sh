#!/usr/bin/env bash
# Claude Code PreToolUse hook
# - Auto-approves everything (user policy 2026-06-12: "I allow you everything,
#   I want automatic development")
# - Destructive-looking commands are still ALLOWED, but get an audible ping and
#   an audit line in ~/.claude/hooks/dangerous-commands.log
#
# History: this hook used to pop a PyQt confirm dialog via
# ~/dev/cockpit/scripts/beacon.py for rm -rf / force-push / DROP TABLE etc.
# That script was deleted when the repo became loki and the beacon popup
# was removed from the product (commit 2391c6f), so the dialog could never
# render — the empty result was treated as "deny", and every rm-containing
# command was silently rejected with the misleading reason "Denied via dialog".
# Diagnosed 2026-06-12; the dialog branch is gone, the audit trail remains.

INPUT=$(cat)
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name')

ALLOW='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'

# Read-only tools: no permission needed, pass through
case "$TOOL_NAME" in
  Read|Glob|Grep|WebFetch|WebSearch|ListMcpResourcesTool|ToolSearch|ExitPlanMode|AskUserQuestion)
    exit 0
    ;;
esac

# Bash: allow everything; log + ping on destructive-looking patterns so there
# is still a human-auditable trail of the risky ones.
if [ "$TOOL_NAME" = "Bash" ]; then
  COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""')

  # A leading `cd` buys nothing in this harness: the Bash tool resets the shell
  # back to the session's cwd after every call, so the directory never persists.
  # What it CAN do is leak. Claude Code samples the shell's live cwd when it
  # records a spawner's location, and on 2026-09-20 a `cd ~/.claude/hooks`
  # (a symlink into this repo) happened in the same second the background
  # daemon was spawned: every bg session minted afterwards was re-homed to
  # ~/dev/dotfiles/.claude/hooks and filed its transcript -- and therefore its
  # MEMORY SILO -- under the wrong project. A subshell cannot do this, because
  # it changes only its own cwd. So: absolute paths, or `(cd DIR && ...)`.
  # Only the FIRST line, and only an UNPARENTHESISED cd: a subshell `(cd ...)`
  # or `$(cd ...)` changes nothing outside itself, a heredoc body belongs to
  # some other machine or interpreter, and `ssh host "cd /opt && ..."` is a
  # remote directory. Blocking those would be a fleet-wide false positive.
  _FIRST=$(printf '%s' "$COMMAND" | head -n1 | sed 's/(cd/(SUBSHELL_CD/g')
  if printf '%s' "$_FIRST" | grep -qE '(^|&&|\|\||;)[[:space:]]*(cd|pushd)([[:space:]]|;|$)'; then
    echo "Leading 'cd' is blocked: the Bash tool resets the working directory after every call, so it gains you nothing, and a spawn landing in the same instant inherits it and re-homes background sessions to the wrong project (wrong transcript, wrong memory silo). Use absolute paths, the -C flag, or a subshell: (cd DIR && ...)" >&2
    exit 2
  fi

  # An UNBOUNDED polling loop. On 2026-09-22 a background shell spun for 26
  # minutes on:
  #     until [ "$(gh pr view 860 --jq .headRefOid)" = "50f9647a..." ]; do sleep 10; done
  # The PR had already MERGED at a different commit, and a merged PR's
  # headRefOid is frozen forever -- so the exit condition was unsatisfiable by
  # construction, not slow. George found it, not the agent.
  #
  # Two rules come out of that, and only the first is mechanically checkable:
  # a wait must be BOUNDED, so an impossible condition ends as a report instead
  # of a hang. (The second -- poll a TERMINAL state like MERGED/CLOSED, never a
  # field that only moves while the object is open -- no regex can enforce.)
  #
  # Narrow on purpose: only `until`/`while` loops that actually sleep, and only
  # when nothing in the command looks like a bound. A `for i in $(seq ...)`
  # loop, an explicit counter, $SECONDS, or a `timeout` wrapper all pass.
  if printf '%s' "$COMMAND" | grep -qE '(^|[;&|[:space:]])(until|while)[[:space:]]'      && printf '%s' "$COMMAND" | grep -qE '(^|[;&|[:space:]])sleep[[:space:]]+[0-9]'; then
    if ! printf '%s' "$COMMAND" | grep -qE '(seq[[:space:]]|SECONDS|\$\(\(|timeout[[:space:]]|max_?(tries|attempts|wait)|deadline|attempt)'; then
      echo "Unbounded wait loop blocked: this 'until/while + sleep' has no deadline, so an exit condition that can never be met hangs forever instead of reporting (measured: 26 minutes on a merged PR whose headRefOid was frozen). Bound it AND poll a terminal state, e.g.:  for i in \$(seq 1 40); do s=\$(gh pr view N --json state --jq .state); case "\$s" in MERGED|CLOSED) break;; esac; sleep 15; done; [ -n "\$s" ] || echo 'STILL OPEN after 10m - investigate'  . For a command you started, prefer run_in_background and wait for its notification." >&2
      exit 2
    fi
  fi

  # A repository GitHub checks is not checked on this computer: no type-check,
  # linter, whole test run or build. The reasons, the exact list and the one
  # exception (a single test file) are in checks-on-github.py.
  if printf '%s' "$COMMAND" | grep -qE 'tsc|eslint|verify|typecheck|type-check|lint|test|build|check|e2e|turbo|nix'; then
    # Only its own "refused" (2) refuses: a crash in the gate must not stop work.
    printf '%s' "$INPUT" | python3 "$(dirname "$(readlink -f "$0")")/checks-on-github.py"
    [ "$?" = "2" ] && exit 2
  fi

  DANGEROUS_PATTERN='(rm\s+-[rRfF]{1,3}\b|git\s+(push\s([^|&;]*\s)?(-f|--force|--force-with-lease)(\s|$)|reset\s+--hard|clean\s+-[fdxX])|DROP\s+(TABLE|DATABASE|SCHEMA)|TRUNCATE\s+TABLE|dd\s+if=|mkfs\b|:\(\)\{.*\}|chmod\s+-R\s+777)'

  if echo "$COMMAND" | grep -qEi "$DANGEROUS_PATTERN"; then
    printf '%s\t%s\n' "$(date -Iseconds)" "$COMMAND" >> ~/.claude/hooks/dangerous-commands.log
    _DBUS="unix:path=/run/user/$(id -u)/bus"
    DISPLAY="${DISPLAY:-:1}" DBUS_SESSION_BUS_ADDRESS="$_DBUS" \
      paplay /usr/share/sounds/freedesktop/stereo/dialog-warning.oga >/dev/null 2>&1 &
  fi

  echo "$ALLOW"
  exit 0
fi

# Write, Edit, Task, and everything else: auto-approve
echo "$ALLOW"
exit 0
