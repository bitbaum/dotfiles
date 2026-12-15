#!/usr/bin/env python3
"""Refuse a repository's checks on this computer when GitHub runs them.

Called by pre-tool-use.sh with the hook's JSON on stdin. Exit 2 (and a message
on stderr) refuses the command; exit 0 lets it through.

Why: the rule "GitHub checks it, do not check it here" was written down three
times and still broken, because the same instructions also said "run lint,
typecheck and the affected tests locally" and every agent obeyed. On
2026-12-15 six builders each ran a type-check on a four-core laptop. A rule an
agent has to remember is not a rule; this is the rule as a gate.

What is refused, in a repository GitHub checks: the type-check, the linter, a
whole test run, a build, and `verify`. What stays allowed: ONE test file (the
one being written), formatting, git, and anything in a repository GitHub does
not check.

Where a repository's checks run is decided in two places, the repository's own
file first:
  scripts/ci/where-checks-run.json   {"whole": "github" | "here"}   (Loki's switch)
  forge-ops tiers.conf               github | ghcheck = GitHub checks it
"""
import json
import os
import re
import subprocess
import sys

OPTS = r"(?:(?:--dir|-C|--prefix|--cwd|--filter|-F)[\s=]+\S+\s+|(?:exec|run|dlx|-s|--silent|-w|-r)\s+)*"
RUNNERS = r"(?:(?:pnpm|npm|yarn|npx|bunx)\s+" + OPTS + r")?"
SCRIPT = r"(?:verify|record-verify|typecheck|type-check|tsc|lint|lint:[\w:-]+|test|test:[\w:-]+|build|build:[\w:-]+|check|check:all|e2e)"
ONE_FILE = re.compile(r"[\w./@\[\]()-]+\.(?:test|spec)\.[cm]?[jt]sx?\b|[\w./@\[\]()-]+/[\w.@\[\]()-]+\.[cm]?[jt]sx?\b")


def strip(command: str) -> str:
    """The command without what it merely mentions: heredoc bodies and quoted text."""
    out, lines, i = [], command.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*['\"]?(\w+)['\"]?", line)
        if m:
            i += 1
            while i < len(lines) and lines[i].strip() != m.group(1):
                i += 1
        i += 1
    text = "\n".join(out)
    # Left to right, as a shell reads it: whichever quote opens first owns
    # everything up to its own closing mark. Two passes (all '...' and then all
    # "...") paired the apostrophe in "GitHub's build" with a later one and
    # left the words in between looking like a command.
    res, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == "\\" and i + 1 < n:
            res.append(text[i : i + 2])
            i += 2
        elif c == "'":
            j = text.find("'", i + 1)
            res.append("''")
            i = n if j < 0 else j + 1
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            res.append('""')
            i = j + 1
        else:
            res.append(c)
            i += 1
    return "".join(res)


def heavy(text: str):
    """The first thing in the command that is a whole check, or None."""
    for part in re.split(r"&&|\|\||[;|\n()]", text):
        p = part.strip()
        p = re.sub(r"^(?:\w+=\S*\s+)+", "", p)  # VAR=value prefixes
        p = re.sub(r"^(?:timeout\s+\S+|time|nice(?:\s+-n\s*\d+)?|exec|command)\s+", "", p)
        p = re.sub(r"^(?:\w+=\S*\s+)+", "", p)
        if re.match(RUNNERS + r"tsc\b", p):
            return "the type-check"
        if re.match(RUNNERS + r"eslint\b", p):
            return "the linter"
        if re.match(RUNNERS + r"next\s+build\b", p):
            return "a build"
        if re.match(RUNNERS + r"(?:turbo|nx)\s+run\b", p):
            return "a whole run"
        if re.match(r"(?:\S*/)?record-verify\b", p):
            return "the whole check"
        m = re.match(r"(?:pnpm|npm|yarn)\s+" + OPTS + r"(" + SCRIPT + r")(?:\s|$)", p)
        if m and not ONE_FILE.search(p):
            return f"`{m.group(1)}`"
        m = re.match(RUNNERS + r"(vitest|jest|playwright\s+test)\b", p)
        if m and not ONE_FILE.search(p):
            return "a whole test run"
    return None


def dirs(text: str, cwd: str):
    found = [cwd] if cwd else []
    for m in re.finditer(r"(?:\bcd|-C|--dir|--prefix|--cwd)\s+([~/.\w$-][^\s;&|)]*)", text):
        d = os.path.expandvars(os.path.expanduser(m.group(1)))
        found.append(d if os.path.isabs(d) else os.path.join(cwd or ".", d))
    return found


def git(d: str, *args: str) -> str:
    try:
        r = subprocess.run(["git", "-C", d, *args], capture_output=True, text=True, timeout=5)
        return r.stdout.strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def tiers() -> dict:
    path = os.environ.get("CHECKS_TIERS_FILE")
    if path:
        try:
            text = open(path).read()
        except OSError:
            text = ""
    else:
        text = git(os.environ.get("FORGE_OPS_DIR", os.path.expanduser("~/dev/forge-ops")), "show", "origin/main:tiers.conf")
    out = {}
    for line in text.splitlines():
        parts = line.split("#")[0].split()
        if len(parts) >= 2:
            out[parts[0]] = parts[1]
    return out


def github_checks(d: str):
    """The repository's name when GitHub checks it, else None."""
    root = git(d, "rev-parse", "--show-toplevel")
    if not root:
        return None
    name = re.sub(r"\.git$", "", git(root, "remote", "get-url", "origin").rstrip("/"))
    name = re.split(r"[/:]", name)[-1] if name else os.path.basename(root)
    try:
        whole = json.load(open(os.path.join(root, "scripts/ci/where-checks-run.json"))).get("whole")
        if whole in ("github", "here"):
            return name if whole == "github" else None
    except (OSError, ValueError):
        pass
    return name if tiers().get(name) in ("github", "ghcheck") else None


def main() -> int:
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return 0
    command = (data.get("tool_input") or {}).get("command") or ""
    if not re.search(r"tsc|eslint|verify|typecheck|type-check|lint|test|build|check|e2e|turbo|nx", command):
        return 0
    text = strip(command)
    if re.match(r"\s*(?:ssh|gh|git|curl|grep|rg|cat|echo|ls|sed|awk|jq)\b", text) and not re.search(r"&&|;|\n|\(", text):
        return 0  # one plain command that only talks about a check
    what = heavy(text)
    if not what:
        return 0
    for d in dirs(text, data.get("cwd") or os.getcwd()):
        name = github_checks(d)
        if name:
            sys.stderr.write(
                f"Not on this computer: {what} for {name}. GitHub checks this repository, for free, "
                "and this computer has four cores that the owner is using.\n"
                "Do this instead: commit, push the branch, and open the pull request "
                "(as a draft if it must not merge yet: `gh pr create --draft`). "
                "Read the result with `gh pr checks <number> --watch`. A red run is fixed by pushing again.\n"
                "Still allowed here: ONE test file you are writing or debugging "
                "(for example `pnpm exec tsx scripts/test/<one>.ts`), and formatting.\n"
                "If you run several agents, tell each of them the same: edit and commit only.\n"
                "The owner alone can move a repository's checks to this computer: "
                "scripts/ci/where-checks-run.json, or forge-ops tiers.conf.\n"
            )
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
