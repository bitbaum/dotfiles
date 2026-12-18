#!/usr/bin/env bash
# The gate that keeps a GitHub-checked repository's checks off this computer.
# Exact in both directions: a type-check slipping through costs the laptop;
# refusing `git commit -m "fix the build"` or a remote `ssh box "pnpm run build"`
# would stop the fleet.
set -uo pipefail
HOOK="${1:-$(dirname "$0")/../pre-tool-use.sh}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mk() {  # $1 = repo name
  git init -q "$T/$1"; git -C "$T/$1" remote add origin "git@github.com:bitbaum/$1.git"
}
mk pub; mk priv; mk switched
mkdir -p "$T/switched/scripts/ci"; echo '{"whole":"here"}' > "$T/switched/scripts/ci/where-checks-run.json"
printf 'pub github\nswitched github\npriv heavy\n' > "$T/tiers"
export CHECKS_TIERS_FILE="$T/tiers"
fail=0
run() {  # $1 = BLOCK|ALLOW, $2 = cwd, $3 = command
  local json rc got
  json=$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","cwd":sys.argv[1],"tool_input":{"command":sys.argv[2]}}))' "$2" "$3")
  printf '%s' "$json" | bash "$HOOK" >/dev/null 2>&1; rc=$?
  if [ "$rc" = "2" ]; then got=BLOCK; else got=ALLOW; fi
  if [ "$got" = "$1" ]; then echo "  ok   $got  ${3%%$'\n'*}"
  else echo "  FAIL expected=$1 got=$got  ${3%%$'\n'*}" >&2; fail=1; fi
}
echo "a GitHub-checked repository: whole checks are refused"
run BLOCK "$T/pub" 'pnpm exec tsc --noEmit'
run BLOCK "$T/pub" 'npx tsc -p .'
run BLOCK "$T/pub" 'pnpm run typecheck'
run BLOCK "$T/pub" 'pnpm lint'
run BLOCK "$T/pub" 'pnpm exec eslint src'
run BLOCK "$T/pub" 'pnpm run verify'
run BLOCK "$T/pub" 'pnpm run test:unit'
run BLOCK "$T/pub" 'npm test'
run BLOCK "$T/pub" 'pnpm run build'
run BLOCK "$T/pub" 'timeout 600 pnpm exec next build'
run BLOCK "$T/pub" 'pnpm exec vitest run'
run BLOCK "$T/pub" 'git status && pnpm exec tsc --noEmit 2>&1 | tail -5'
run BLOCK "$T/pub" 'NODE_ENV=test pnpm run test'
run BLOCK "$T"     "(cd $T/pub && pnpm exec tsc --noEmit)"
run BLOCK "$T"     "pnpm --dir $T/pub run build"
echo "one test file, formatting and talk about checks stay allowed"
run ALLOW "$T/pub" 'pnpm exec tsx scripts/test/one-thing.ts'
run ALLOW "$T/pub" 'pnpm exec vitest run src/lib/one.test.ts'
run ALLOW "$T/pub" 'node --test lib/domain/one.test.ts'
run ALLOW "$T/pub" 'pnpm exec prettier --write src'
run ALLOW "$T/pub" 'git commit -m "fix: the build and the lint, run tsc"'
run ALLOW "$T/pub" 'gh pr checks 12 --watch'
run ALLOW "$T/pub" 'grep -rn "pnpm run build" docs'
run ALLOW "$T/pub" 'ssh ubuntu@box "cd /opt/app && pnpm run build"'
run ALLOW "$T/pub" $'cat > notes.md <<EOF\npnpm run build\npnpm exec tsc\nEOF'
run ALLOW "$T/pub" 'pnpm install'
run ALLOW "$T/pub" "printf '%s' \"GitHub's build of the commit; next build is free\" >> notes; ps | grep -E \"next build|tsc\""
run ALLOW "$T/pub" "git commit -m \"it's fine\" && echo \"don't run pnpm run build\""
run BLOCK "$T/pub" "echo \"it's time\" && pnpm run build"
echo "a repository GitHub does not check, or one switched to this computer, is left alone"
run ALLOW "$T/priv" 'pnpm run verify'
run ALLOW "$T/priv" 'pnpm exec tsc --noEmit'
run ALLOW "$T/switched" 'pnpm run test:unit'
run ALLOW "$T" 'pnpm exec tsc --noEmit'
exit $fail
